#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <unistd.h>
#import <dispatch/dispatch.h>

typedef NS_ENUM(NSInteger, GPUMode) {
    GPUModeAuto = 0,
    GPUModeIntegrated = 1,
    GPUModeDiscrete = 2
};

static NSArray<NSString *> *modeTitles(void) {
    return @[@"Авто", @"Intel (встроенная)", @"Radeon (дискретная)"];
}

static NSArray<NSString *> *defaultModeTitles(void) {
    return @[@"Авто", @"Radeon (дискретная)"];
}

#pragma mark - GPU Controller

@interface GPUController : NSObject
- (BOOL)setMode:(GPUMode)mode;
- (BOOL)getActiveIntegrated:(BOOL *)isIntegrated;
- (BOOL)hasExternalDisplay;
- (NSArray<NSNumber *> *)dgpuTaskPIDs;
@end

@implementation GPUController

enum {
    kSelectorOpen = 0,
    kSelectorClose = 1,
    kSelectorSetMux = 2,
    kSelectorGetMux = 3
};
enum {
    kMuxDisableFeature = 0,
    kMuxEnableFeature = 1
};
enum {
    kMuxForceSwitch = 2,
    kMuxGpuSelect = 4,
    kMuxSwitchPolicy = 5,
    kMuxGraphicsCard = 7
};

- (io_connect_t)openConnection {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleGraphicsControl"));
    if (!service) return 0;
    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) return 0;
    kr = IOConnectCallScalarMethod(conn, kSelectorOpen, NULL, 0, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        IOServiceClose(conn);
        return 0;
    }
    return conn;
}

- (void)closeConnection:(io_connect_t)conn {
    IOConnectCallScalarMethod(conn, kSelectorClose, NULL, 0, NULL, NULL);
    IOServiceClose(conn);
}

- (BOOL)getMux:(io_connect_t)conn which:(uint64_t)which out:(uint64_t *)out {
    uint64_t input[2] = {1, which};
    uint64_t value = 0;
    uint32_t outputCount = 1;
    kern_return_t kr = IOConnectCallScalarMethod(conn, kSelectorGetMux, input, 2, &value, &outputCount);
    if (kr != KERN_SUCCESS) return NO;
    if (out) *out = value;
    return YES;
}

- (void)setMux:(io_connect_t)conn state:(uint64_t)state arg:(uint64_t)arg {
    uint64_t input[3] = {1, state, arg};
    IOConnectCallScalarMethod(conn, kSelectorSetMux, input, 3, NULL, NULL);
}

- (BOOL)getActiveIntegrated:(BOOL *)isIntegrated {
    io_connect_t conn = [self openConnection];
    if (!conn) return NO;
    uint64_t value = 0;
    BOOL ok = [self getMux:conn which:kMuxGraphicsCard out:&value];
    [self closeConnection:conn];
    if (!ok) return NO;
    if (isIntegrated) *isIntegrated = (value != 0);
    return YES;
}

- (BOOL)hasExternalDisplay {
    CGDirectDisplayID ids[16];
    CGDisplayCount count = 0;
    if (CGGetOnlineDisplayList(16, ids, &count) != kCGErrorSuccess) return NO;
    for (CGDisplayCount i = 0; i < count; i++) {
        if (!CGDisplayIsBuiltin(ids[i])) return YES;
    }
    return NO;
}

- (NSArray<NSNumber *> *)dgpuTaskPIDs {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleGraphicsControl"));
    if (!service) return @[];
    CFMutableDictionaryRef properties = NULL;
    NSMutableArray<NSNumber *> *result = [NSMutableArray array];
    if (IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS && properties) {
        NSDictionary *dict = CFBridgingRelease(properties);
        id list = dict[@"task-list"];
        if ([list isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)list) {
                if ([item isKindOfClass:[NSNumber class]]) [result addObject:item];
            }
        }
    }
    IOObjectRelease(service);
    return result;
}

- (BOOL)setMode:(GPUMode)mode {
    io_connect_t conn = [self openConnection];
    if (!conn) return NO;

    if (mode == GPUModeDiscrete) {
        // Disabling automatic graphics switching forces the discrete GPU.
        [self setMux:conn state:kMuxEnableFeature arg:(1ULL << 0)];
        [self setMux:conn state:kMuxSwitchPolicy arg:0];
        [self setMux:conn state:kMuxGpuSelect arg:0];
        for (int i = 0; i < 15; i++) {
            usleep(200000);
            uint64_t value = 0;
            [self getMux:conn which:kMuxGraphicsCard out:&value];
            if (value == 0) break;
        }
    } else {
        // Restore automatic switching; macOS moves back to the integrated GPU
        // when nothing holds the discrete GPU anymore.
        [self setMux:conn state:kMuxEnableFeature arg:(1ULL << 0)];
        [self setMux:conn state:kMuxSwitchPolicy arg:0];
        [self setMux:conn state:kMuxGpuSelect arg:1];
        for (int i = 0; i < 10; i++) {
            usleep(200000);
            uint64_t value = 0;
            [self getMux:conn which:kMuxGraphicsCard out:&value];
            if (value != 0) break;
        }
    }
    [self closeConnection:conn];
    return YES;
}

@end

#pragma mark - App Delegate

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate>
@end

@implementation AppDelegate {
    GPUController *_gpu;
    NSMutableArray<NSDictionary *> *_rules;
    GPUMode _defaultMode;
    GPUMode _globalMode;
    GPUMode _desiredMode;
    GPUMode _appliedMode;
    BOOL _hasApplied;
    BOOL _isSwitching;
    BOOL _externalDisplay;
    NSArray<NSNumber *> *_blockers;
    NSTimer *_timer;
    NSMutableSet<NSNumber *> *_selfLaunchedPIDs;
    NSMutableDictionary<NSString *, NSDate *> *_lastIntegratedRelaunch;
    NSMutableSet<NSNumber *> *_failedAutoRelaunchPIDs;
    BOOL _launchingDirect;
    BOOL _qtOpenGLAlways;
    BOOL _qtGlobalOpenGLActive;

    NSWindow *_window;
    NSTableView *_tableView;
    NSTextField *_statusLabel;
    NSTextField *_blockerLabel;
    NSButton *_restartButton;
    NSPopUpButton *_defaultPopup;
    NSStatusItem *_statusItem;
    NSInteger _statusTitleState;
    NSMenuItem *_menuStatusItem;
    NSMenuItem *_globalAutoItem;
    NSMenuItem *_globalIntelItem;
    NSMenuItem *_globalRadeonItem;
    NSMenuItem *_autostartItem;
    NSMenuItem *_qtOpenGLItem;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _gpu = [[GPUController alloc] init];
        _rules = [NSMutableArray array];
        _blockers = @[];
        _defaultMode = GPUModeAuto;
        _globalMode = GPUModeAuto;
        _desiredMode = GPUModeAuto;
        _externalDisplay = NO;
        _isSwitching = NO;
        _hasApplied = NO;
        _statusTitleState = -1;
        _selfLaunchedPIDs = [NSMutableSet set];
        _lastIntegratedRelaunch = [NSMutableDictionary dictionary];
        _failedAutoRelaunchPIDs = [NSMutableSet set];
    }
    return self;
}

#pragma mark Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self loadRules];
    [self seedRules];
    _qtOpenGLAlways = [[NSUserDefaults standardUserDefaults] boolForKey:@"qtOpenGLAlways"];
    [self syncQtOpenGLEnvironment];
    [self buildStatusItem];
    [self buildWindow];

    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [nc addObserver:self selector:@selector(appChanged:) name:NSWorkspaceWillLaunchApplicationNotification object:nil];
    [nc addObserver:self selector:@selector(appChanged:) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [nc addObserver:self selector:@selector(appChanged:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];

    _timer = [NSTimer scheduledTimerWithTimeInterval:0.75 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    [self tick];
    // Приложения с правилом Intel, уже держащие Radeon, переводим на встроенную автоматически.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self adoptBlockingIntegratedApps];
    });
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return NO; }

- (void)applicationWillTerminate:(NSNotification *)notification {
    [_timer invalidate];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [self restoreQtOpenGLEnvironmentIfNeeded];
}

- (void)appChanged:(NSNotification *)notification {
    NSRunningApplication *app = notification.userInfo[NSWorkspaceApplicationKey];
    BOOL isWillLaunch = [notification.name isEqualToString:NSWorkspaceWillLaunchApplicationNotification];
    BOOL isLaunch = [notification.name isEqualToString:NSWorkspaceDidLaunchApplicationNotification];
    BOOL isTerminate = [notification.name isEqualToString:NSWorkspaceDidTerminateApplicationNotification];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (app) {
            NSNumber *pid = @(app.processIdentifier);
            if (isTerminate) {
                [self->_selfLaunchedPIDs removeObject:pid];
                [self->_failedAutoRelaunchPIDs removeObject:pid];
            } else if (isWillLaunch) {
                if (!self->_launchingDirect
                    && ![self->_selfLaunchedPIDs containsObject:pid]
                    && self->_globalMode != GPUModeDiscrete) {
                    NSDictionary *rule = [self integratedRuleForApp:app];
                    if (rule) [self autoRelaunchForAppIfNeeded:app force:YES];
                }
            } else if (isLaunch) {
                if ([self->_selfLaunchedPIDs containsObject:pid]) {
                    [self->_selfLaunchedPIDs removeObject:pid];
                } else if (self->_globalMode != GPUModeDiscrete) {
                    [self autoRelaunchForAppIfNeeded:app force:NO];
                }
            }
        }
        [self tick];
    });
}

#pragma mark Persistence

- (void)loadRules {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *stored = [defaults arrayForKey:@"rules"];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in stored) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *dict = item;
            NSString *path = dict[@"path"];
            if (![path isKindOfClass:[NSString class]]) continue;
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
            [_rules addObject:[dict mutableCopy]];
        }
    }
    id storedDefault = [defaults objectForKey:@"defaultMode"];
    if ([storedDefault isKindOfClass:[NSNumber class]]) {
        NSInteger v = [storedDefault integerValue];
        _defaultMode = (v == GPUModeDiscrete) ? GPUModeDiscrete : GPUModeAuto;
    }
    id storedGlobal = [defaults objectForKey:@"globalMode"];
    if ([storedGlobal isKindOfClass:[NSNumber class]]) {
        NSInteger v = [storedGlobal integerValue];
        if (v == GPUModeAuto || v == GPUModeIntegrated || v == GPUModeDiscrete) {
            _globalMode = (GPUMode)v;
        }
    }
}

- (void)saveRules {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:[_rules copy] forKey:@"rules"];
    [defaults setObject:@(_defaultMode) forKey:@"defaultMode"];
    [defaults setObject:@(_globalMode) forKey:@"globalMode"];
    [defaults synchronize];
}

- (NSDictionary *)makeRuleForPath:(NSString *)path mode:(GPUMode)mode {
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    NSString *name = bundle ? [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] : nil;
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        name = bundle ? [bundle objectForInfoDictionaryKey:@"CFBundleName"] : nil;
    }
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        name = [[path lastPathComponent] stringByDeletingPathExtension];
    }
    NSString *bundleID = bundle.bundleIdentifier ?: @"";
    return @{@"path": path, @"bundleID": bundleID, @"name": name, @"mode": @(mode)};
}

- (void)seedRules {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults boolForKey:@"seeded"]) return;
    NSArray *seeds = @[
        @[@"/Applications/Max.app", @(GPUModeIntegrated)],
        @[@"/Applications/Hearthstone/Hearthstone.app", @(GPUModeDiscrete)]
    ];
    for (NSArray *seed in seeds) {
        NSString *path = seed[0];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
        BOOL exists = NO;
        for (NSDictionary *rule in _rules) {
            if ([rule[@"path"] isEqualToString:path]) { exists = YES; break; }
        }
        if (exists) continue;
        NSDictionary *rule = [self makeRuleForPath:path mode:[seed[1] integerValue]];
        if (rule) [_rules addObject:rule];
    }
    _defaultMode = GPUModeAuto;
    [defaults setBool:YES forKey:@"seeded"];
    [self saveRules];
}

#pragma mark UI

- (NSString *)statusTitleForIntegrated:(BOOL)isIntegrated haveActive:(BOOL)haveActive {
    if (!haveActive) return @"GPU";
    return isIntegrated ? @"Intel" : @"AMD";
}

- (void)buildStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"GPU";
    _statusTitleState = 0;
    _statusItem.button.toolTip = @"GPU Switch";

    NSMenu *menu = [[NSMenu alloc] init];
    _menuStatusItem = [[NSMenuItem alloc] initWithTitle:@"Сейчас: …" action:nil keyEquivalent:@""];
    _menuStatusItem.enabled = NO;
    [menu addItem:_menuStatusItem];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Открыть GPU Switch" action:@selector(showWindowAction:) keyEquivalent:@""];
    openItem.target = self;
    [menu addItem:openItem];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *gpuItem = [[NSMenuItem alloc] initWithTitle:@"Видеокарта" action:nil keyEquivalent:@""];
    NSMenu *gpuMenu = [[NSMenu alloc] initWithTitle:@"Видеокарта"];
    NSArray<NSString *> *globalTitles = @[@"Авто (по правилам)", @"Intel (встроенная)", @"Radeon (дискретная)"];
    NSMutableArray<NSMenuItem *> *globalItems = [NSMutableArray array];
    for (NSUInteger i = 0; i < globalTitles.count; i++) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:globalTitles[i] action:@selector(selectGlobalMode:) keyEquivalent:@""];
        item.tag = (NSInteger)i;
        item.target = self;
        [gpuMenu addItem:item];
        [globalItems addObject:item];
    }
    _globalAutoItem = globalItems[0];
    _globalIntelItem = globalItems[1];
    _globalRadeonItem = globalItems[2];
    gpuItem.submenu = gpuMenu;
    [menu addItem:gpuItem];

    _autostartItem = [[NSMenuItem alloc] initWithTitle:@"Запускать при входе" action:@selector(toggleAutostart:) keyEquivalent:@""];
    _autostartItem.target = self;
    [menu addItem:_autostartItem];
    _qtOpenGLItem = [[NSMenuItem alloc] initWithTitle:@"Qt-приложения: всегда OpenGL" action:@selector(toggleQtOpenGL:) keyEquivalent:@""];
    _qtOpenGLItem.target = self;
    _qtOpenGLItem.toolTip = @"Глобально задаёт QSG_RHI_BACKEND=opengl для новых GUI-приложений: правила Intel срабатывают сразу, без перезапуска, но настройка затрагивает все Qt-приложения.";
    [menu addItem:_qtOpenGLItem];

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Выход" action:@selector(terminate:) keyEquivalent:@"q"];
    [menu addItem:quitItem];
    _statusItem.menu = menu;
}

- (void)buildWindow {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 840, 600)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"GPU Switch";
    _window.releasedWhenClosed = NO;
    [_window center];

    NSView *content = _window.contentView;
    NSStackView *root = [[NSStackView alloc] initWithFrame:NSZeroRect];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 10;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [root.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [root.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
        [root.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-16]
    ]];

    NSTextField *title = [NSTextField labelWithString:@"GPU Switch"];
    title.font = [NSFont boldSystemFontOfSize:18];
    [root addArrangedSubview:title];

    _statusLabel = [NSTextField labelWithString:@"Определяю видеокарту…"];
    _statusLabel.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [root addArrangedSubview:_statusLabel];

    _blockerLabel = [NSTextField wrappingLabelWithString:@""];
    _blockerLabel.textColor = [NSColor secondaryLabelColor];
    _blockerLabel.font = [NSFont systemFontOfSize:12];
    _blockerLabel.hidden = YES;
    [root addArrangedSubview:_blockerLabel];
    [_blockerLabel.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    _restartButton = [NSButton buttonWithTitle:@"Перезапустить держащие Radeon" target:self action:@selector(restartBlockers:)];
    _restartButton.bezelStyle = NSBezelStyleRounded;
    _restartButton.hidden = YES;
    [root addArrangedSubview:_restartButton];

    NSStackView *defaultRow = [[NSStackView alloc] initWithFrame:NSZeroRect];
    defaultRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    defaultRow.spacing = 8;
    defaultRow.alignment = NSLayoutAttributeCenterY;
    NSTextField *defaultLabel = [NSTextField labelWithString:@"Для приложений без правила:"];
    _defaultPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_defaultPopup addItemsWithTitles:defaultModeTitles()];
    [_defaultPopup selectItemAtIndex:(_defaultMode == GPUModeDiscrete ? 1 : 0)];
    _defaultPopup.target = self;
    _defaultPopup.action = @selector(defaultModeChanged:);
    [defaultRow addArrangedSubview:defaultLabel];
    [defaultRow addArrangedSubview:_defaultPopup];
    [_defaultPopup.widthAnchor constraintEqualToConstant:200].active = YES;
    [root addArrangedSubview:defaultRow];

    NSTextField *header = [NSTextField labelWithString:@"Правила для приложений"];
    header.font = [NSFont boldSystemFontOfSize:13];
    [root addArrangedSubview:header];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSBezelBorder;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll.heightAnchor constraintEqualToConstant:300].active = YES;

    _tableView = [[NSTableView alloc] initWithFrame:NSZeroRect];
    _tableView.headerView = nil;
    _tableView.rowHeight = 44;
    _tableView.intercellSpacing = NSMakeSize(0, 2);
    _tableView.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"ruleColumn"];
    column.width = 780;
    column.resizingMask = NSTableColumnAutoresizingMask;
    [_tableView addTableColumn:column];
    scroll.documentView = _tableView;
    [root addArrangedSubview:scroll];
    [scroll.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    NSButton *addButton = [NSButton buttonWithTitle:@"Добавить приложение…" target:self action:@selector(addApp:)];
    addButton.bezelStyle = NSBezelStyleRounded;
    [root addArrangedSubview:addButton];

    NSTextField *hint = [NSTextField wrappingLabelWithString:@"Radeon — принудительно включает дискретную видеокарту, пока запущено приложение с этим правилом. Intel — запускает приложение с обходом на OpenGL и автоматически перезапускает его на встроенной, даже если приложение открыли не из GPU Switch; если оно уже держит Radeon — тоже перезапустит (проверено на Max). Авто — macOS решает сама. Правило применяется сразу при нажатии «Запустить»."];
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = [NSColor secondaryLabelColor];
    [root addArrangedSubview:hint];
    [hint.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    // Окно создаётся скрытым: автозапуск не должен открывать его при входе.
}

- (void)showWindowAction:(id)sender {
    if (!_window) [self buildWindow];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

#pragma mark Table

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)_rules.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)_rules.count) return nil;
    NSDictionary *rule = _rules[(NSUInteger)row];

    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    stack.spacing = 8;
    stack.alignment = NSLayoutAttributeCenterY;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:8],
        [stack.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-8],
        [stack.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor]
    ]];

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.image = [[NSWorkspace sharedWorkspace] iconForFile:rule[@"path"]];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:24],
        [icon.heightAnchor constraintEqualToConstant:24]
    ]];

    NSTextField *name = [NSTextField labelWithString:rule[@"name"]];
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    [name setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [name setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [popup addItemsWithTitles:modeTitles()];
    [popup selectItemAtIndex:[rule[@"mode"] integerValue]];
    popup.target = self;
    popup.action = @selector(ruleModeChanged:);

    NSButton *launch = [NSButton buttonWithTitle:@"Запустить" target:self action:@selector(launchRuleAction:)];
    launch.bezelStyle = NSBezelStyleRounded;
    NSButton *remove = [NSButton buttonWithTitle:@"Удалить" target:self action:@selector(removeRuleAction:)];
    remove.bezelStyle = NSBezelStyleRounded;

    [stack addArrangedSubview:icon];
    [stack addArrangedSubview:name];
    [stack addArrangedSubview:popup];
    [stack addArrangedSubview:launch];
    [stack addArrangedSubview:remove];
    [popup.widthAnchor constraintEqualToConstant:180].active = YES;
    return cell;
}

- (void)ruleModeChanged:(NSPopUpButton *)sender {
    NSInteger row = [_tableView rowForView:sender];
    if (row < 0 || row >= (NSInteger)_rules.count) return;
    NSInteger index = sender.indexOfSelectedItem;
    if (index < 0 || index > 2) return;
    NSMutableDictionary *rule = [_rules[(NSUInteger)row] mutableCopy];
    rule[@"mode"] = @(index);
    _rules[(NSUInteger)row] = rule;
    [self saveRules];
    [self tick];
}

- (void)launchRuleAction:(NSButton *)sender {
    NSInteger row = [_tableView rowForView:sender];
    if (row < 0 || row >= (NSInteger)_rules.count) return;
    [self launchRule:_rules[(NSUInteger)row]];
}

- (void)removeRuleAction:(NSButton *)sender {
    NSInteger row = [_tableView rowForView:sender];
    if (row < 0 || row >= (NSInteger)_rules.count) return;
    [_rules removeObjectAtIndex:(NSUInteger)row];
    [self saveRules];
    [_tableView reloadData];
    [self tick];
}

- (void)defaultModeChanged:(NSPopUpButton *)sender {
    NSInteger index = sender.indexOfSelectedItem;
    if (index < 0 || index > 1) return;
    _defaultMode = (index == 1) ? GPUModeDiscrete : GPUModeAuto;
    [self saveRules];
    [self tick];
}

- (void)selectGlobalMode:(NSMenuItem *)sender {
    NSInteger tag = sender.tag;
    if (tag < GPUModeAuto || tag > GPUModeDiscrete) return;
    _globalMode = (GPUMode)tag;
    [self saveRules];
    [self tick];
}

#pragma mark Autostart

- (NSString *)autostartPlistPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/local.gpuswitch.plist"];
}

- (BOOL)autostartEnabled {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self autostartPlistPath]];
}

- (BOOL)setAutostartEnabled:(BOOL)enabled {
    NSString *path = [self autostartPlistPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;
    if (!enabled) {
        if (![fm fileExistsAtPath:path]) return YES;
        if (![fm removeItemAtPath:path error:&error]) {
            NSLog(@"GPU Switch: не удалось удалить %@: %@", path, error);
            return NO;
        }
        return YES;
    }
    NSString *executable = [[NSBundle mainBundle] executablePath];
    if (!executable || ![fm fileExistsAtPath:executable]) return NO;
    if (![fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
       withIntermediateDirectories:YES attributes:nil error:&error]) {
        NSLog(@"GPU Switch: не удалось создать каталог LaunchAgents: %@", error);
        return NO;
    }
    NSDictionary *plist = @{
        @"Label": @"local.gpuswitch",
        @"ProgramArguments": @[executable],
        @"RunAtLoad": @YES,
        @"ProcessType": @"Interactive",
        @"LimitLoadToSessionType": @"Aqua"
    };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&error];
    if (!data) {
        NSLog(@"GPU Switch: не удалось собрать LaunchAgent: %@", error);
        return NO;
    }
    if (![data writeToFile:path options:NSDataWritingAtomic error:&error]) {
        NSLog(@"GPU Switch: не удалось записать %@: %@", path, error);
        return NO;
    }
    return YES;
}

- (void)toggleAutostart:(id)sender {
    BOOL want = ![self autostartEnabled];
    if (![self setAutostartEnabled:want]) {
        NSLog(@"GPU Switch: не удалось изменить автозапуск");
    }
    [self updateUI];
}

- (NSString *)launchctlGetenv:(NSString *)name {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments = @[@"getenv", name];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = [NSPipe pipe];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) return nil;
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) return nil;
    NSString *value = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    value = [value stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    return value.length > 0 ? value : nil;
}

- (void)launchctlRun:(NSArray<NSString *> *)arguments {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments = arguments;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        NSLog(@"GPU Switch: launchctl %@ не запустился: %@", arguments, error);
        return;
    }
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        NSLog(@"GPU Switch: launchctl %@ завершился с кодом %d", arguments, task.terminationStatus);
    }
}

- (void)restoreQtOpenGLEnvironmentIfNeeded {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults boolForKey:@"qtOpenGLModified"]) return;
    NSString *original = [defaults stringForKey:@"qtOpenGLOriginal"];
    if (original.length > 0) {
        [self launchctlRun:@[@"setenv", @"QSG_RHI_BACKEND", original]];
    } else {
        [self launchctlRun:@[@"unsetenv", @"QSG_RHI_BACKEND"]];
    }
    [defaults removeObjectForKey:@"qtOpenGLModified"];
    [defaults removeObjectForKey:@"qtOpenGLOriginal"];
}

- (void)syncQtOpenGLEnvironment {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *current = [self launchctlGetenv:@"QSG_RHI_BACKEND"];
    if (_qtOpenGLAlways) {
        if (![current isEqualToString:@"opengl"]) {
            if (![defaults boolForKey:@"qtOpenGLModified"]) {
                [defaults setBool:YES forKey:@"qtOpenGLModified"];
                [defaults setObject:(current ?: @"") forKey:@"qtOpenGLOriginal"];
            }
            [self launchctlRun:@[@"setenv", @"QSG_RHI_BACKEND", @"opengl"]];
        }
    } else {
        [self restoreQtOpenGLEnvironmentIfNeeded];
    }
    NSString *now = [self launchctlGetenv:@"QSG_RHI_BACKEND"];
    _qtGlobalOpenGLActive = [now isEqualToString:@"opengl"];
}

- (void)toggleQtOpenGL:(id)sender {
    _qtOpenGLAlways = !_qtOpenGLAlways;
    [[NSUserDefaults standardUserDefaults] setBool:_qtOpenGLAlways forKey:@"qtOpenGLAlways"];
    [self syncQtOpenGLEnvironment];
    [self updateUI];
    if (_qtGlobalOpenGLActive) {
        [self adoptBlockingIntegratedApps];
    }
}

- (void)addApp:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedFileTypes = @[@"app"];
    panel.treatsFilePackagesAsDirectories = NO;
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.message = @"Выберите приложение (.app)";
    panel.prompt = @"Добавить";
    if ([panel runModal] != NSModalResponseOK) return;
    NSURL *url = panel.URL;
    if (!url) return;
    NSString *path = [[url URLByResolvingSymlinksInPath] path];
    for (NSDictionary *rule in _rules) {
        if ([rule[@"path"] isEqualToString:path]) return;
    }
    NSDictionary *rule = [self makeRuleForPath:path mode:GPUModeAuto];
    if (!rule) return;
    [_rules addObject:rule];
    [self saveRules];
    [_tableView reloadData];
    [self tick];
}

#pragma mark Engine

- (BOOL)rule:(NSDictionary *)rule matchesApp:(NSRunningApplication *)app {
    if (app.terminated) return NO;
    NSString *ruleID = rule[@"bundleID"];
    if (ruleID.length > 0 && app.bundleIdentifier && [app.bundleIdentifier isEqualToString:ruleID]) return YES;
    NSURL *bundleURL = app.bundleURL;
    if (bundleURL) {
        NSString *appPath = [[bundleURL URLByResolvingSymlinksInPath] path];
        if (appPath && [appPath isEqualToString:rule[@"path"]]) return YES;
    }
    return NO;
}

- (NSArray<NSNumber *> *)runningRuleModes {
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSMutableArray<NSNumber *> *result = [NSMutableArray array];
    for (NSDictionary *rule in _rules) {
        for (NSRunningApplication *app in apps) {
            if ([self rule:rule matchesApp:app]) {
                [result addObject:rule[@"mode"]];
                break;
            }
        }
    }
    return result;
}

- (void)tick {
    if (_isSwitching) { [self updateUI]; return; }

    GPUMode desired;
    if (_globalMode != GPUModeAuto) {
        desired = _globalMode;
    } else {
        NSArray<NSNumber *> *explicitModes = [self runningRuleModes];
        if ([explicitModes containsObject:@(GPUModeDiscrete)]) {
            desired = GPUModeDiscrete;
        } else if (explicitModes.count > 0) {
            desired = GPUModeAuto;
        } else {
            desired = (_defaultMode == GPUModeDiscrete) ? GPUModeDiscrete : GPUModeAuto;
        }
    }
    _desiredMode = desired;

    pid_t myPID = getpid();
    NSMutableArray<NSNumber *> *blockers = [NSMutableArray array];
    for (NSNumber *pidNumber in [_gpu dgpuTaskPIDs]) {
        if (pidNumber.intValue != myPID) [blockers addObject:pidNumber];
    }
    _blockers = [blockers copy];
    _externalDisplay = [_gpu hasExternalDisplay];

    BOOL activeIntegrated = NO;
    BOOL haveActive = [_gpu getActiveIntegrated:&activeIntegrated];

    BOOL needsApply = (!_hasApplied || _appliedMode != desired);
    if (haveActive) {
        if (desired == GPUModeDiscrete && activeIntegrated) needsApply = YES;
        if (desired != GPUModeDiscrete && !activeIntegrated
            && _blockers.count == 0 && !_externalDisplay) {
            needsApply = YES;
        }
    }
    if (!needsApply) { [self updateUI]; return; }

    _isSwitching = YES;
    [self updateUI];
    GPUMode modeToApply = desired;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = [self->_gpu setMode:modeToApply];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_isSwitching = NO;
            if (ok) {
                self->_appliedMode = modeToApply;
                self->_hasApplied = YES;
            }
            [self tick];
        });
    });
}

- (void)updateUI {
    BOOL activeIntegrated = NO;
    BOOL haveActive = [_gpu getActiveIntegrated:&activeIntegrated];
    NSString *activeText = haveActive ? (activeIntegrated ? @"Intel (встроенная)" : @"Radeon (дискретная)") : @"неизвестно";

    NSInteger titleState = haveActive ? (activeIntegrated ? 1 : 2) : 0;
    if (titleState != _statusTitleState) {
        _statusTitleState = titleState;
        _statusItem.button.title = [self statusTitleForIntegrated:activeIntegrated haveActive:haveActive];
    }
    _statusItem.button.toolTip = [NSString stringWithFormat:@"GPU Switch · активно: %@", activeText];

    NSString *modeText;
    NSString *shortMode;
    if (_globalMode == GPUModeDiscrete) {
        modeText = @"Radeon (глобально)";
        shortMode = @"Radeon";
    } else if (_globalMode == GPUModeIntegrated) {
        modeText = @"Intel (глобально)";
        shortMode = @"Intel";
    } else if (_desiredMode == GPUModeDiscrete) {
        modeText = @"Radeon (правило приложения)";
        shortMode = @"Radeon (правило)";
    } else {
        modeText = @"Авто";
        shortMode = @"Авто";
    }
    NSMutableString *line = [NSMutableString stringWithFormat:@"Сейчас: %@ · режим: %@", activeText, modeText];
    if (_isSwitching) [line appendString:@" · переключаю…"];
    _statusLabel.stringValue = line;
    _menuStatusItem.title = [NSString stringWithFormat:@"Сейчас: %@ · %@", activeText, shortMode];

    _globalAutoItem.state = (_globalMode == GPUModeAuto) ? NSControlStateValueOn : NSControlStateValueOff;
    _globalIntelItem.state = (_globalMode == GPUModeIntegrated) ? NSControlStateValueOn : NSControlStateValueOff;
    _globalRadeonItem.state = (_globalMode == GPUModeDiscrete) ? NSControlStateValueOn : NSControlStateValueOff;
    _autostartItem.state = [self autostartEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    _qtOpenGLItem.state = _qtOpenGLAlways ? NSControlStateValueOn : NSControlStateValueOff;

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSString *> *restartNames = [NSMutableArray array];
    pid_t myPID = getpid();
    for (NSNumber *pidNumber in _blockers) {
        if (pidNumber.intValue == myPID) continue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pidNumber.intValue];
        if (!app) continue;
        NSString *name = app.localizedName ?: [NSString stringWithFormat:@"PID %@", pidNumber];
        [names addObject:name];
        if ([self appHasIntegratedRule:app]) [restartNames addObject:name];
    }

    if (_desiredMode == GPUModeDiscrete) {
        if (_globalMode == GPUModeDiscrete) {
            _blockerLabel.stringValue = @"Radeon включена глобально (меню «Видеокарта → Radeon»).";
        } else {
            _blockerLabel.stringValue = @"Дискретная Radeon включена: запущено приложение с правилом Radeon.";
        }
        _blockerLabel.hidden = NO;
        _restartButton.hidden = YES;
    } else if (restartNames.count > 0) {
        _blockerLabel.stringValue = [NSString stringWithFormat:@"Radeon держат: %@. Их можно перезапустить на Intel с обходом OpenGL.", [restartNames componentsJoinedByString:@", "]];
        _blockerLabel.hidden = NO;
        _restartButton.title = [@"Перезапустить на Intel: " stringByAppendingString:[restartNames componentsJoinedByString:@", "]];
        _restartButton.hidden = NO;
    } else if (names.count > 0) {
        _blockerLabel.stringValue = [NSString stringWithFormat:@"Radeon используют: %@. Для них нет правила Intel.", [names componentsJoinedByString:@", "]];
        _blockerLabel.hidden = NO;
        _restartButton.hidden = YES;
    } else if (_externalDisplay) {
        _blockerLabel.stringValue = @"Подключён внешний монитор — Radeon активна, это нормально.";
        _blockerLabel.hidden = NO;
        _restartButton.hidden = YES;
    } else {
        _blockerLabel.hidden = YES;
        _restartButton.hidden = YES;
    }
}

- (BOOL)appHasIntegratedRule:(NSRunningApplication *)app {
    for (NSDictionary *rule in _rules) {
        if ([rule[@"mode"] integerValue] == GPUModeIntegrated && [self rule:rule matchesApp:app]) return YES;
    }
    return NO;
}

- (BOOL)pidIsBlocking:(pid_t)pid {
    for (NSNumber *pidNumber in _blockers) {
        if (pidNumber.intValue == pid) return YES;
    }
    return NO;
}

- (void)restartBlockers:(id)sender {
    if (_isSwitching) return;
    pid_t myPID = getpid();
    NSMutableArray<NSRunningApplication *> *apps = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *rulesToRelaunch = [NSMutableArray array];
    for (NSNumber *pidNumber in _blockers) {
        if (pidNumber.intValue == myPID) continue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pidNumber.intValue];
        if (!app) continue;
        for (NSDictionary *rule in _rules) {
            if ([rule[@"mode"] integerValue] == GPUModeIntegrated && [self rule:rule matchesApp:app]) {
                [apps addObject:app];
                [rulesToRelaunch addObject:rule];
                break;
            }
        }
    }
    if (apps.count == 0) return;

    _isSwitching = YES;
    [self updateUI];
    for (NSRunningApplication *app in apps) [app terminate];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 50; i++) {
            usleep(200000);
            BOOL stillThere = NO;
            for (NSRunningApplication *app in apps) {
                if (!app.terminated) { stillThere = YES; break; }
            }
            if (!stillThere) break;
        }
        [self->_gpu setMode:GPUModeAuto];
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSUInteger i = 0; i < rulesToRelaunch.count; i++) {
                if (apps[i].terminated) {
                    [self launchDirectWithIntegratedEnv:rulesToRelaunch[i]];
                }
            }
            self->_isSwitching = NO;
            self->_appliedMode = GPUModeAuto;
            self->_hasApplied = YES;
            [self tick];
        });
    });
}

- (NSDictionary *)integratedRuleForApp:(NSRunningApplication *)app {
    for (NSDictionary *rule in _rules) {
        if ([rule[@"mode"] integerValue] == GPUModeIntegrated && [self rule:rule matchesApp:app]) return rule;
    }
    return nil;
}

- (NSString *)autoRelaunchKeyForRule:(NSDictionary *)rule {
    NSString *key = rule[@"bundleID"];
    if (key.length == 0) key = rule[@"path"];
    if (key.length == 0) key = rule[@"name"];
    return key;
}

- (void)autoRelaunchForAppIfNeeded:(NSRunningApplication *)app force:(BOOL)force {
    if (app.terminated || _globalMode == GPUModeDiscrete || _qtGlobalOpenGLActive) return;
    NSDictionary *rule = [self integratedRuleForApp:app];
    if (!rule) return;
    NSString *key = [self autoRelaunchKeyForRule:rule];
    NSDate *now = [NSDate date];
    NSDate *last = key ? _lastIntegratedRelaunch[key] : nil;
    if (last && [now timeIntervalSinceDate:last] < 2.0) return;
    if (_isSwitching) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self autoRelaunchForAppIfNeeded:app force:force];
        });
        return;
    }
    if (key) _lastIntegratedRelaunch[key] = now;
    [self relaunchAppForIntegratedRule:app rule:rule force:force];
}

- (void)relaunchAppForIntegratedRule:(NSRunningApplication *)app rule:(NSDictionary *)rule force:(BOOL)force {
    if (_isSwitching || app.terminated) return;
    BOOL discreteRuleRunning = [[self runningRuleModes] containsObject:@(GPUModeDiscrete)];
    NSString *key = [self autoRelaunchKeyForRule:rule];
    _isSwitching = YES;
    [self updateUI];
    if (force) {
        // Свежий запуск из Dock/Spotlight: приложение ещё не успело ничего сделать,
        // поэтому закрываем его жёстко и сразу запускаем с обходом на Intel.
        [app forceTerminate];
    } else {
        [app terminate];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 50; i++) {
            usleep(200000);
            if (app.terminated) break;
        }
        BOOL terminated = app.terminated;
        if (terminated && !discreteRuleRunning) [self->_gpu setMode:GPUModeAuto];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (terminated) {
                [self launchDirectWithIntegratedEnv:rule];
                if (!discreteRuleRunning) {
                    self->_appliedMode = GPUModeAuto;
                    self->_hasApplied = YES;
                }
            } else {
                NSLog(@"GPU Switch: %@ не закрылось — автоперезапуск отменён", rule[@"name"] ?: rule[@"path"]);
                if (force) {
                    if (key) self->_lastIntegratedRelaunch[key] = nil;
                } else {
                    [self->_failedAutoRelaunchPIDs addObject:@(app.processIdentifier)];
                }
            }
            self->_isSwitching = NO;
            [self tick];
            if (terminated) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self adoptBlockingIntegratedApps];
                });
            }
        });
    });
}

- (void)adoptBlockingIntegratedApps {
    if (_globalMode == GPUModeDiscrete) return;
    if (_isSwitching) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self adoptBlockingIntegratedApps];
        });
        return;
    }
    pid_t myPID = getpid();
    for (NSNumber *pidNumber in _blockers) {
        if (pidNumber.intValue == myPID) continue;
        if ([_selfLaunchedPIDs containsObject:pidNumber]) continue;
        if ([_failedAutoRelaunchPIDs containsObject:pidNumber]) continue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pidNumber.intValue];
        if (!app || app.terminated) continue;
        NSDictionary *rule = [self integratedRuleForApp:app];
        if (!rule) continue;
        [self relaunchAppForIntegratedRule:app rule:rule force:NO];
        return;
    }
}

- (BOOL)launchDirectWithIntegratedEnv:(NSDictionary *)rule {
    NSString *path = rule[@"path"];
    if (!path) return NO;
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    NSURL *executable = bundle.executableURL;
    if (!executable) return NO;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = executable;
    NSMutableDictionary *environment = [[[NSProcessInfo processInfo] environment] mutableCopy];
    environment[@"QSG_RHI_BACKEND"] = @"opengl";
    task.environment = environment;
    task.currentDirectoryURL = bundle.bundleURL;

    NSError *error = nil;
    _launchingDirect = YES;
    BOOL ok = [task launchAndReturnError:&error];
    _launchingDirect = NO;
    if (!ok) {
        NSLog(@"GPU Switch: не удалось запустить %@: %@", path, error);
    } else {
        // Помечаем PID, чтобы собственное событие запуска не вызвало автоперезапуск по кругу.
        [_selfLaunchedPIDs addObject:@(task.processIdentifier)];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            [task waitUntilExit];
        });
    }
    return ok;
}

- (NSRunningApplication *)runningAppForRule:(NSDictionary *)rule {
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        if ([self rule:rule matchesApp:app]) return app;
    }
    return nil;
}

- (void)launchRule:(NSDictionary *)rule {
    if (_isSwitching) return;
    NSString *path = rule[@"path"];
    if (!path || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    GPUMode mode = (GPUMode)[rule[@"mode"] integerValue];

    NSRunningApplication *running = [self runningAppForRule:rule];
    if (running) {
        if (mode == GPUModeIntegrated && [self pidIsBlocking:running.processIdentifier]) {
            [self restartBlockers:nil];
        } else {
            [running activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        }
        return;
    }

    BOOL discreteRuleRunning = [[self runningRuleModes] containsObject:@(GPUModeDiscrete)];
    _isSwitching = YES;
    [self updateUI];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (mode == GPUModeDiscrete) {
            [self->_gpu setMode:GPUModeDiscrete];
        } else if (!discreteRuleRunning) {
            [self->_gpu setMode:GPUModeAuto];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (mode == GPUModeIntegrated) {
                [self launchDirectWithIntegratedEnv:rule];
            } else {
                NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
                config.activates = YES;
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:config completionHandler:nil];
            }
            self->_isSwitching = NO;
            if (mode == GPUModeDiscrete) {
                self->_appliedMode = GPUModeDiscrete;
                self->_hasApplied = YES;
            } else if (!discreteRuleRunning) {
                self->_appliedMode = GPUModeAuto;
                self->_hasApplied = YES;
            }
            [self tick];
        });
    });
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        // Меню-бар приложение: без иконки в Dock и без Cmd+Tab
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
