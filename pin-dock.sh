#!/bin/bash
set -euo pipefail

# ==============================================================================
# pin-dock.sh — 将 macOS 程序坞固定在主屏幕（多显示器防跑偏）
#
# 工作原理：
#   1. 保留 macOS「显示器具有单独的空间」特性（副屏继续保留顶部菜单栏与独立全屏）。
#   2. 通过轻量级原生后台守护进程监控鼠标位置：当鼠标移到任意副屏的最底边触发区
#      （且下方没有其他显示器）时，将光标轻柔阻挡在底边上方 3px 处，阻止系统触发
#      程序坞跨屏迁移（无需辅助功能权限，CPU 占用极低）。
#   3. 若启动前或睡眠唤醒后程序坞已停留在副屏，自动将其拉回主屏。
#
# 用法：
#   ./pin-dock.sh start        编译并立即在后台启动守护进程
#   ./pin-dock.sh stop         停止守护进程
#   ./pin-dock.sh status       查看运行状态、显示器布局与当前程序坞所在屏幕
#   ./pin-dock.sh install      安装为开机自启服务（LaunchAgent）并立即启动
#   ./pin-dock.sh uninstall    卸载开机自启服务并清理编译产物
#   ./pin-dock.sh native-on    备选：关闭系统「显示器具有单独的空间」（需注销生效）
#   ./pin-dock.sh native-off   恢复系统「显示器具有单独的空间」（需注销生效）
# ==============================================================================

APP_DIR="$HOME/Library/Application Support/PinDock"
BIN_PATH="$APP_DIR/pin-dock-daemon"
SRC_PATH="$APP_DIR/pin-dock-daemon.m"
PID_FILE="$APP_DIR/pin-dock.pid"
LOG_FILE="$HOME/Library/Logs/pin-dock.log"
PLIST_LABEL="com.local.pin-dock"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

EDGE_MARGIN="${PIN_DOCK_MARGIN:-3}"

ensure_dirs() {
    mkdir -p "$APP_DIR" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
}

write_source() {
    cat <<'OBJC_EOF' > "$SRC_PATH"
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <signal.h>
#import <stdlib.h>
#import <stdio.h>

static volatile sig_atomic_t gRunning = 1;
static CGFloat gEdgeMargin = 3.0;
static NSTimeInterval gLastRecoverTime = 0;
static BOOL gDebug = NO;
static uint64_t gTickCount = 0;

static void handleSignal(int sig) {
    (void)sig;
    gRunning = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}

static BOOL isDockOrientationBottom(void) {
    CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
    CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("orientation"), CFSTR("com.apple.dock"));
    if (!val) {
        return YES; // macOS default is bottom
    }
    BOOL isBottom = YES;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        isBottom = (CFStringCompare((CFStringRef)val, CFSTR("bottom"), kCFCompareCaseInsensitive) == kCFCompareEqualTo);
    }
    CFRelease(val);
    return isBottom;
}

static BOOL isDockAutohideEnabled(void) {
    CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
    Boolean exists = false;
    Boolean autohide = CFPreferencesGetAppBooleanValue(CFSTR("autohide"), CFSTR("com.apple.dock"), &exists);
    return exists ? (autohide ? YES : NO) : NO;
}

static void logMessage(NSString *msg) {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    fprintf(stdout, "[%s] %s\n", [[fmt stringFromDate:[NSDate date]] UTF8String], [msg UTF8String]);
    fflush(stdout);
}

@interface PinDockGuard : NSObject {
    CGDirectDisplayID _displays[16];
    CGRect _bounds[16];
    uint32_t _displayCount;
    CGDirectDisplayID _mainDisplayID;
    BOOL _dockBottom;
    BOOL _dockAutohide;
    NSTimeInterval _lastPrefsCheck;
    NSTimeInterval _lastEscapeCheck;
    dispatch_source_t _timer;
    BOOL _timerConfigured;
    BOOL _fastMode;
}
- (void)start;
- (void)refreshDisplays;
@end

static void displayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)display;
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return;
    }
    PinDockGuard *guard = (__bridge PinDockGuard *)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        [guard refreshDisplays];
    });
}

@implementation PinDockGuard

- (instancetype)init {
    self = [super init];
    if (self) {
        _displayCount = 0;
        _mainDisplayID = CGMainDisplayID();
        _dockBottom = YES;
        _dockAutohide = NO;
        _lastPrefsCheck = 0;
        _lastEscapeCheck = 0;
        _timerConfigured = NO;
        _fastMode = NO;
    }
    return self;
}

- (void)refreshDisplays {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, _displays, &count) == kCGErrorSuccess) {
        _displayCount = count;
        _mainDisplayID = CGMainDisplayID();
        for (uint32_t i = 0; i < count; i++) {
            _bounds[i] = CGDisplayBounds(_displays[i]);
        }
    }
}

- (void)refreshPrefsIfNeeded:(NSTimeInterval)now {
    if (now - _lastPrefsCheck < 5.0) {
        return;
    }
    _lastPrefsCheck = now;
    _dockBottom = isDockOrientationBottom();
    _dockAutohide = isDockAutohideEnabled();
}

- (BOOL)hasDisplayBelowX:(CGFloat)x bottomY:(CGFloat)bottomY excludingIndex:(uint32_t)idx {
    CGPoint probe = CGPointMake(x, bottomY + 2.0);
    for (uint32_t i = 0; i < _displayCount; i++) {
        if (i == idx) continue;
        if (CGRectContainsPoint(_bounds[i], probe)) {
            return YES;
        }
    }
    return NO;
}

- (void)recoverDockIfEscaped:(NSTimeInterval)now {
    if (!_dockBottom || _dockAutohide || _displayCount <= 1) {
        return;
    }
    if (now - _lastEscapeCheck < 2.0) {
        return;
    }
    _lastEscapeCheck = now;
    _mainDisplayID = CGMainDisplayID();

    BOOL mainHasDock = NO;
    BOOL secondaryHasDock = NO;
    NSString *escapedName = nil;

    for (NSScreen *screen in [NSScreen screens]) {
        NSDictionary *desc = [screen deviceDescription];
        CGDirectDisplayID did = [desc[@"NSScreenNumber"] unsignedIntValue];
        CGFloat bottomInset = screen.visibleFrame.origin.y - screen.frame.origin.y;
        if (did == _mainDisplayID) {
            if (bottomInset > 10.0) {
                mainHasDock = YES;
            }
        } else {
            if (bottomInset > 10.0) {
                secondaryHasDock = YES;
                escapedName = screen.localizedName;
            }
        }
    }

    if (secondaryHasDock && !mainHasDock && (now - gLastRecoverTime > 8.0)) {
        gLastRecoverTime = now;
        logMessage([NSString stringWithFormat:@"检测到程序坞位于副屏 (%@)，正在将其恢复到主屏...", escapedName ?: @"Unknown"]);
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/killall"];
        task.arguments = @[@"Dock"];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            logMessage([NSString stringWithFormat:@"恢复程序坞失败: %@", err.localizedDescription]);
        }
    }
}

- (void)updateTimerIntervalFast:(BOOL)fast {
    if (_timer == nil) {
        return;
    }
    if (_timerConfigured && _fastMode == fast) {
        return;
    }
    _timerConfigured = YES;
    _fastMode = fast;
    uint64_t intervalMs = fast ? 8 : 45;
    uint64_t leewayMs = fast ? 2 : 12;
    dispatch_source_set_timer(
        _timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(intervalMs * NSEC_PER_MSEC)),
        intervalMs * NSEC_PER_MSEC,
        leewayMs * NSEC_PER_MSEC
    );
}

- (void)tick {
    if (!gRunning) return;
    gTickCount++;
    if (gDebug && gTickCount == 1) {
        logMessage(@"调试: 定时器首次触发正常");
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    [self refreshPrefsIfNeeded:now];
    [self recoverDockIfEscaped:now];

    if (!_dockBottom || _displayCount <= 1) {
        [self updateTimerIntervalFast:NO];
        return;
    }

    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return;
    CGPoint loc = CGEventGetLocation(ev);
    CFRelease(ev);

    // Never interfere while cursor is on the main display
    for (uint32_t i = 0; i < _displayCount; i++) {
        if (_displays[i] == _mainDisplayID && CGRectContainsPoint(_bounds[i], loc)) {
            [self updateTimerIntervalFast:NO];
            return;
        }
    }

    BOOL nearSecondaryBottom = NO;

    for (uint32_t i = 0; i < _displayCount; i++) {
        if (_displays[i] == _mainDisplayID) {
            continue;
        }
        CGRect b = _bounds[i];
        // Use [minX, maxX] with main-display excluded above, and inclusive maxY for exact bottom-edge hits
        if (loc.x >= CGRectGetMinX(b) && loc.x <= CGRectGetMaxX(b) &&
            loc.y >= CGRectGetMinY(b) && loc.y <= CGRectGetMaxY(b)) {

            CGFloat bottomY = CGRectGetMaxY(b);
            CGFloat distFromBottom = bottomY - loc.y;

            if (distFromBottom <= 80.0 && ![self hasDisplayBelowX:loc.x bottomY:bottomY excludingIndex:i]) {
                nearSecondaryBottom = YES;
                if (distFromBottom <= gEdgeMargin) {
                    CGPoint safePoint = CGPointMake(loc.x, bottomY - (gEdgeMargin + 1.0));
                    CGWarpMouseCursorPosition(safePoint);
                    CGAssociateMouseAndMouseCursorPosition(true);
                    if (gDebug) {
                        logMessage([NSString stringWithFormat:@"调试: 拦截副屏底边光标 (%.1f, %.1f) -> (%.1f, %.1f)", loc.x, loc.y, safePoint.x, safePoint.y]);
                    }
                }
            }
            break;
        }
    }

    [self updateTimerIntervalFast:nearSecondaryBottom];
}

- (void)start {
    [self refreshDisplays];
    _dockBottom = isDockOrientationBottom();
    _dockAutohide = isDockAutohideEnabled();
    _lastPrefsCheck = [NSDate timeIntervalSinceReferenceDate];

    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, (__bridge void *)self);

    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        [self refreshDisplays];
        [self recoverDockIfEscaped:[NSDate timeIntervalSinceReferenceDate]];
    }];

    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserverForName:NSWorkspaceDidWakeNotification
                                                                    object:nil
                                                                     queue:[NSOperationQueue mainQueue]
                                                                usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self refreshDisplays];
            [self recoverDockIfEscaped:[NSDate timeIntervalSinceReferenceDate]];
        });
    }];

    logMessage([NSString stringWithFormat:@"PinDock 已启动（检测到 %u 块显示器，主屏 ID=%u，底边保护距离=%.0fpx）",
                _displayCount, _mainDisplayID, gEdgeMargin]);

    // Startup check in case Dock is already on a secondary display
    [self recoverDockIfEscaped:[NSDate timeIntervalSinceReferenceDate]];

    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{
        [weakSelf tick];
    });
    [self updateTimerIntervalFast:NO];
    dispatch_resume(_timer);
}

@end

static void printStatusOnly(void) {
    CGDirectDisplayID mainID = CGMainDisplayID();
    BOOL bottom = isDockOrientationBottom();
    BOOL autohide = isDockAutohideEnabled();
    printf("Dock 位置: %s | 自动隐藏: %s\n", bottom ? "bottom (底部)" : "非底部", autohide ? "开启" : "关闭");
    printf("当前显示器列表:\n");
    for (NSScreen *screen in [NSScreen screens]) {
        NSDictionary *desc = [screen deviceDescription];
        CGDirectDisplayID did = [desc[@"NSScreenNumber"] unsignedIntValue];
        CGRect b = CGDisplayBounds(did);
        CGFloat bottomInset = screen.visibleFrame.origin.y - screen.frame.origin.y;
        BOOL isMain = (did == mainID);
        BOOL hasDock = (!autohide && bottom && bottomInset > 10.0);
        printf("  - %-18s [ID=%u] 分辨率=%.0fx%.0f 坐标=(%.0f,%.0f)%s%s\n",
               [screen.localizedName UTF8String],
               did,
               b.size.width, b.size.height,
               b.origin.x, b.origin.y,
               isMain ? " [主屏]" : " [副屏]",
               hasDock ? " <-- 程序坞当前在此屏" : "");
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--status") == 0) {
                [NSApplication sharedApplication];
                printStatusOnly();
                return 0;
            } else if (strcmp(argv[i], "--debug") == 0) {
                gDebug = YES;
            } else if (strcmp(argv[i], "--margin") == 0 && i + 1 < argc) {
                double m = atof(argv[++i]);
                if (m >= 1.0 && m <= 20.0) {
                    gEdgeMargin = (CGFloat)m;
                }
            }
        }

        signal(SIGTERM, handleSignal);
        signal(SIGINT, handleSignal);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        PinDockGuard *guard = [[PinDockGuard alloc] init];
        [guard start];

        [NSApp run];
    }
    return 0;
}
OBJC_EOF
}

build_binary() {
    ensure_dirs
    if [[ ! -x "$BIN_PATH" || "$SCRIPT_PATH" -nt "$BIN_PATH" ]]; then
        echo "正在编译轻量级原生守护程序..."
        write_source
        /usr/bin/clang -O2 -fobjc-arc \
            -framework Cocoa \
            -framework CoreGraphics \
            -framework CoreFoundation \
            "$SRC_PATH" -o "$BIN_PATH"
        chmod +x "$BIN_PATH"
        echo "编译完成：$BIN_PATH"
    fi
}

is_running() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            local cmd
            cmd="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
            if [[ "$cmd" == *"pin-dock-daemon"* ]]; then
                echo "$pid"
                return 0
            fi
        fi
    fi
    local pg
    pg="$(pgrep -f "$BIN_PATH" | head -n 1 || true)"
    if [[ -n "$pg" ]]; then
        echo "$pg"
        return 0
    fi
    return 1
}

cmd_start() {
    build_binary
    local pid
    if pid="$(is_running)"; then
        echo "PinDock 已在运行中（PID: ${pid}）"
        return 0
    fi
    nohup "$BIN_PATH" --margin "$EDGE_MARGIN" >> "$LOG_FILE" 2>&1 </dev/null &
    pid=$!
    echo "$pid" > "$PID_FILE"
    sleep 0.4
    if kill -0 "$pid" 2>/dev/null; then
        echo "PinDock 已启动（PID: ${pid}），程序坞已固定在主屏。"
        echo "日志文件：${LOG_FILE}"
    else
        echo "启动失败，请查看日志：${LOG_FILE}" >&2
        exit 1
    fi
}

cmd_stop() {
    if launchctl list "$PLIST_LABEL" >/dev/null 2>&1; then
        launchctl bootout "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || launchctl unload "$PLIST_PATH" 2>/dev/null || true
    fi
    local pid
    if pid="$(is_running)"; then
        kill "$pid" 2>/dev/null || true
        sleep 0.3
        if kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
        echo "PinDock 已停止。"
    else
        rm -f "$PID_FILE"
        echo "PinDock 当前未在运行。"
    fi
}

cmd_status() {
    build_binary
    echo "=== PinDock 状态 ==="
    local pid
    if pid="$(is_running)"; then
        echo "后台守护进程: 运行中 (PID: $pid)"
    else
        echo "后台守护进程: 未运行"
    fi
    if [[ -f "$PLIST_PATH" ]]; then
        echo "开机自启服务: 已安装 ($PLIST_PATH)"
    else
        echo "开机自启服务: 未安装（可执行 $0 install 开启）"
    fi
    local spans
    spans="$(defaults read com.apple.spaces spans-displays 2>/dev/null || echo 0)"
    if [[ "$spans" == "1" ]]; then
        echo "显示器独立空间: 已关闭 (spans-displays=1)"
    else
        echo "显示器独立空间: 已开启 (spans-displays=0)"
    fi
    echo ""
    "$BIN_PATH" --status
}

cmd_install() {
    build_binary
    cmd_stop >/dev/null 2>&1 || true

    cat <<PLIST_EOF > "$PLIST_PATH"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--margin</string>
        <string>${EDGE_MARGIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_FILE}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_FILE}</string>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
PLIST_EOF

    launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || launchctl load -w "$PLIST_PATH"
    sleep 0.5
    local pid
    if pid="$(is_running)"; then
        echo "已安装并启用开机自启服务（PID: ${pid}）！"
        echo "Plist：${PLIST_PATH}"
        echo "日志：${LOG_FILE}"
    else
        echo "服务已写入但未检测到进程，请检查日志：${LOG_FILE}" >&2
        exit 1
    fi
}

cmd_uninstall() {
    cmd_stop
    rm -f "$PLIST_PATH" "$BIN_PATH" "$SRC_PATH" "$PID_FILE"
    rmdir "$APP_DIR" 2>/dev/null || true
    echo "已完全卸载开机自启服务并清理生成的文件。"
}

cmd_native_on() {
    defaults write com.apple.spaces spans-displays -bool true
    echo "已关闭「显示器具有单独的空间」(spans-displays=true)。"
    echo "注意：需退出登录并重新登录（或重启 Mac）后生效；生效后副屏将不再显示独立菜单栏，程序坞将由系统原生固定在主屏。"
}

cmd_native_off() {
    defaults write com.apple.spaces spans-displays -bool false
    echo "已恢复开启「显示器具有单独的空间」(spans-displays=false)。"
    echo "注意：需退出登录并重新登录（或重启 Mac）后生效。"
}

usage() {
    cat <<EOF
用法: $(basename "$0") <命令>

命令:
  start        编译并立即在后台启动主屏程序坞守护进程（不改变独立空间/副屏菜单栏）
  stop         停止后台守护进程
  status       查看运行状态与当前三屏/多屏程序坞位置
  install      安装为 macOS 开机自启服务（LaunchAgent）并立即运行
  uninstall    卸载开机自启服务并清理编译产物
  native-on    备选方案：关闭系统「显示器具有单独的空间」（需重新登录生效）
  native-off   恢复系统「显示器具有单独的空间」（需重新登录生效）

可选环境变量:
  PIN_DOCK_MARGIN=3   副屏底边阻挡距离（单位像素，默认 3，范围 1-20）
EOF
}

case "${1:-}" in
    start)      cmd_start ;;
    stop)       cmd_stop ;;
    status)     cmd_status ;;
    install)    cmd_install ;;
    uninstall)  cmd_uninstall ;;
    native-on)  cmd_native_on ;;
    native-off) cmd_native_off ;;
    -h|--help|help|"") usage ;;
    *)
        echo "未知命令: $1" >&2
        usage >&2
        exit 1
        ;;
esac
