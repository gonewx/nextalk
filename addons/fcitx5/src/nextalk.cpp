/*
 * SPDX-FileCopyrightText: 2024 Nextalk Project
 * SPDX-License-Identifier: MIT
 *
 * SCP-002 极简架构：
 * - 只保留文本接收和上屏功能
 * - 快捷键由系统原生快捷键 + --toggle 参数处理
 * - 唯一的按键监听是录音期间的 Esc 取消 (其余时间 Esc 原样放行)
 */

#include "nextalk.h"
#include <fcitx-utils/log.h>
#include <fcitx-utils/utf8.h>
#include <fcitx/focusgroup.h>
#include <fcitx/inputcontext.h>
#include <fcitx/inputcontextmanager.h>
#include <fcitx/inputpanel.h>
#include <fcitx/text.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>
#include <fstream>
#include <fcntl.h>
#include <poll.h>
#include <vector>

// Maximum message size (1MB)
constexpr size_t MAX_MESSAGE_SIZE = 1024 * 1024;

// 长度最高位为 1 表示扩展帧，载荷首字节为操作码。旧插件会把它当成超长消息断开连接。
constexpr uint32_t EXTENDED_FRAME = 0x80000000;
constexpr uint8_t OP_REMEMBER = 0x01;
constexpr uint8_t OP_COMMIT_IF_UNCHANGED = 0x02;

// 每条请求固定回复一个字节。旧版的 1 仅表示排队，不再使用。
constexpr uint8_t REPLY_NO_FOCUS = 2;
constexpr uint8_t REPLY_COMMITTED = 3;
constexpr uint8_t REPLY_TARGET_CHANGED = 4;
constexpr uint8_t REPLY_REMEMBERED = 0x10;
constexpr uint8_t REPLY_NOTHING_TO_REMEMBER = 0x11;

namespace fcitx {

FCITX_DEFINE_LOG_CATEGORY(nextalk_log, "nextalk");

#define NEXTALK_DEBUG() FCITX_LOGC(nextalk_log, Debug)
#define NEXTALK_INFO() FCITX_LOGC(nextalk_log, Info)
#define NEXTALK_WARN() FCITX_LOGC(nextalk_log, Warn)
#define NEXTALK_ERROR() FCITX_LOGC(nextalk_log, Error)

NextalkAddon::NextalkAddon(Instance *instance) : instance_(instance) {
    NEXTALK_INFO() << "Nextalk addon initializing (SCP-002 simplified)...";

    // 附加 dispatcher 到主事件循环
    dispatcher_.attach(&instance_->eventLoop());

    // 主循环开始后才接管 Socket：Fcitx5 已经在运行时，重复启动的这一个
    // 会在进入主循环之前退出，不能删掉正在使用的 Socket
    dispatcher_.schedule([this]() { startSocketListener(); });

    // 录音期间的 Esc 取消：PreInputMethod 阶段早于输入法引擎，
    // 保证即使处于拼音组词中也由我们先处理
    keyEventWatcher_ = instance_->watchEvent(
        EventType::InputContextKeyEvent, EventWatcherPhase::PreInputMethod,
        [this](Event &event) {
            handleKeyEvent(static_cast<KeyEvent &>(event));
        });

    NEXTALK_INFO() << "Nextalk addon initialized";
}

NextalkAddon::~NextalkAddon() {
    NEXTALK_INFO() << "Nextalk addon shutting down...";
    keyEventWatcher_.reset();
    stopSocketListener();
    dispatcher_.detach();
}

std::string NextalkAddon::getSocketPath() const {
    const char *runtimeDir = getenv("XDG_RUNTIME_DIR");
    if (runtimeDir) {
        return std::string(runtimeDir) + "/nextalk-fcitx5.sock";
    }
    return "/tmp/nextalk-fcitx5.sock";
}

void NextalkAddon::startSocketListener() {
    running_ = true;
    listenerThread_ = std::thread(&NextalkAddon::socketListenerLoop, this);
}

void NextalkAddon::stopSocketListener() {
    running_ = false;

    {
        std::lock_guard<std::mutex> lock(socketMutex_);
        // accept 和 MSG_WAITALL 都可能阻塞。不能持锁 join，也不能跨线程 close。
        if (serverFd_ >= 0) shutdown(serverFd_, SHUT_RDWR);
        if (clientFd_ >= 0) shutdown(clientFd_, SHUT_RDWR);
    }

    if (listenerThread_.joinable()) {
        listenerThread_.join();
    }

    // 仅当 socket 文件仍是本实例创建的才删除（`fcitx5 -r` 时新实例可能已重建同名文件）
    std::string socketPath = getSocketPath();
    struct stat st;
    if (socketIno_ != 0 && stat(socketPath.c_str(), &st) == 0 &&
        st.st_dev == socketDev_ && st.st_ino == socketIno_) {
        unlink(socketPath.c_str());
    }
}

void NextalkAddon::socketListenerLoop() {
    std::string socketPath = getSocketPath();

    // 删除旧的 socket 文件
    unlink(socketPath.c_str());

    // 创建 Unix Domain Socket
    const int server = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (server < 0) {
        NEXTALK_ERROR() << "Failed to create socket: " << strerror(errno);
        return;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, socketPath.c_str(), sizeof(addr.sun_path) - 1);

    if (bind(server, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        NEXTALK_ERROR() << "Failed to bind socket: " << strerror(errno);
        close(server);
        return;
    }

    struct stat st;
    if (stat(socketPath.c_str(), &st) == 0) {
        socketDev_ = st.st_dev;
        socketIno_ = st.st_ino;
    }

    // Set socket file permissions to 0600 (owner read/write only) for security
    if (chmod(socketPath.c_str(), 0600) < 0) {
        NEXTALK_WARN() << "Failed to set socket permissions: " << strerror(errno);
    }

    if (listen(server, 5) < 0) {
        NEXTALK_ERROR() << "Failed to listen on socket: " << strerror(errno);
        close(server);
        return;
    }

    {
        std::lock_guard<std::mutex> lock(socketMutex_);
        serverFd_ = server;
    }
    NEXTALK_DEBUG() << "Socket ready";

    while (running_) {
        int clientFd = accept4(server, nullptr, nullptr, SOCK_CLOEXEC);
        if (clientFd < 0) {
            if (running_) {
                NEXTALK_ERROR() << "Failed to accept connection: " << strerror(errno);
            }
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(socketMutex_);
            if (!running_) {
                close(clientFd);
                break;
            }
            clientFd_ = clientFd;
        }
        NEXTALK_DEBUG() << "Client connected";
        handleClient(clientFd);
        {
            std::lock_guard<std::mutex> lock(socketMutex_);
            clientFd_ = -1;
        }
        close(clientFd);
        NEXTALK_DEBUG() << "Client disconnected";
    }
    std::lock_guard<std::mutex> lock(socketMutex_);
    serverFd_ = -1;
    close(server);
}

void NextalkAddon::handleClient(int clientFd) {
    // 设置 recv 超时 (30秒)
    struct timeval timeout;
    timeout.tv_sec = 30;
    timeout.tv_usec = 0;
    if (setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0) {
        NEXTALK_WARN() << "Failed to set socket timeout: " << strerror(errno);
    }

    // 协议：4字节长度（小端）+ UTF-8文本，或扩展帧：长度最高位为 1 + 操作码 + 内容
    while (running_) {
        // 读取长度 (with EINTR retry and timeout handling)
        uint32_t len = 0;
        ssize_t n;
        do {
            n = recv(clientFd, &len, sizeof(len), MSG_WAITALL);
        } while (n < 0 && errno == EINTR);

        // 处理超时
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            char probe = 0;
            ssize_t probeResult = send(clientFd, &probe, 0, MSG_NOSIGNAL);
            if (probeResult < 0 && errno != EAGAIN) {
                NEXTALK_DEBUG() << "Client connection lost (timeout probe failed)";
                break;
            }
            continue;
        }

        if (n <= 0) {
            if (n == 0) {
                NEXTALK_DEBUG() << "Client closed connection gracefully";
            } else {
                NEXTALK_DEBUG() << "Client connection error: " << strerror(errno);
            }
            break;
        }

        const bool extended = n == sizeof(len) && (len & EXTENDED_FRAME);
        if (extended) len &= ~EXTENDED_FRAME;

        // 限制最大长度，操作码不计入文本
        if (n != sizeof(len) || !len || len > MAX_MESSAGE_SIZE + (extended ? 1 : 0)) {
            NEXTALK_WARN() << "Message too large: " << len;
            break;
        }

        // 读取文本 (with EINTR retry)
        std::vector<char> buffer(len);
        do {
            n = recv(clientFd, buffer.data(), len, MSG_WAITALL);
        } while (n < 0 && errno == EINTR);

        if (n != static_cast<ssize_t>(len)) {
            NEXTALK_WARN() << "Incomplete message";
            break;
        }

        const uint8_t opcode = extended ? static_cast<uint8_t>(buffer[0]) : 0;
        std::string text(buffer.data() + (extended ? 1 : 0), len - (extended ? 1 : 0));
        // 记录请求不带内容，提交请求必须有文本
        if (extended && !(opcode == OP_REMEMBER && text.empty()) &&
            !(opcode == OP_COMMIT_IF_UNCHANGED && !text.empty())) {
            NEXTALK_WARN() << "Invalid extended request";
            break;
        }
        // 非法 UTF-8 会让 Fcitx5 抛异常退出
        if (!utf8::validate(text)) {
            NEXTALK_WARN() << "Invalid UTF-8";
            break;
        }
        NEXTALK_DEBUG() << "Received input request";

        // 主线程回复时监听线程可能已经关闭并复用了 clientFd。
        // 独立持有描述符，调度被取消时也会释放，不阻塞主循环。
        int fd = fcntl(clientFd, F_DUPFD_CLOEXEC, 0);
        if (fd < 0) break;
        auto reply = std::shared_ptr<int>(new int(fd), [](int *p) {
            close(*p);
            delete p;
        });
        dispatcher_.schedule([this, opcode, text, reply]() {
            // 应用等不到回复就断开并另行处理这段文字，卡住恢复后再提交会重复输入
            struct pollfd peer = {*reply, 0, 0};
            if (poll(&peer, 1, 0) > 0 && (peer.revents & (POLLHUP | POLLERR))) {
                NEXTALK_WARN() << "Client already disconnected, request dropped";
                return;
            }
            const uint8_t ack =
                opcode == OP_REMEMBER
                    ? (rememberTarget() ? REPLY_REMEMBERED : REPLY_NOTHING_TO_REMEMBER)
                    : commitText(text, opcode == OP_COMMIT_IF_UNCHANGED);
            send(*reply, &ack, 1, MSG_NOSIGNAL | MSG_DONTWAIT);
        });
    }

    // 记录只在本连接内有效。经同一队列清除，保证排在本连接的请求之后、下一个连接之前
    dispatcher_.schedule([this]() { clearTarget(); });
}

static std::string runtimePath(const char *name) {
    const char *runtimeDir = getenv("XDG_RUNTIME_DIR");
    if (runtimeDir && *runtimeDir) {
        return std::string(runtimeDir) + "/" + name;
    }
    return std::string("/tmp/") + name;
}

void NextalkAddon::handleKeyEvent(KeyEvent &keyEvent) {
    // 只处理不带修饰键的 Esc，其余按键零开销放行
    if (!keyEvent.key().check(FcitxKey_Escape)) {
        return;
    }

    if (keyEvent.isRelease()) {
        if (swallowEscRelease_) {
            swallowEscRelease_ = false;
            keyEvent.filterAndAccept();
        }
        return;
    }

    if (!isRecordingActive()) {
        return;
    }

    keyEvent.filterAndAccept();
    swallowEscRelease_ = true;
    NEXTALK_INFO() << "Esc pressed while recording, sending cancel";
    sendCancelCommand();
}

bool NextalkAddon::isRecordingActive() const {
    // Nextalk 录音期间写入该文件 (内容为其 PID)，结束时删除。
    // 校验 PID 存活，防止应用崩溃残留的文件永久吞掉 Esc。
    std::ifstream marker(runtimePath("nextalk-recording"));
    if (!marker) {
        return false;
    }
    long pid = 0;
    if (!(marker >> pid) || pid <= 0) {
        return false;
    }
    return kill(static_cast<pid_t>(pid), 0) == 0 || errno == EPERM;
}

void NextalkAddon::sendCancelCommand() const {
    // 非阻塞发送：运行在 Fcitx5 主线程，绝不能因应用无响应而卡住输入法
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        NEXTALK_WARN() << "Failed to create cancel socket: " << strerror(errno);
        return;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    std::string path = runtimePath("nextalk.sock");
    strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);

    if (connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) < 0) {
        NEXTALK_WARN() << "Failed to connect to Nextalk: " << strerror(errno);
        close(fd);
        return;
    }

    // 与 single_instance.dart 相同的协议：4 字节小端长度 + UTF-8 命令
    static const char command[] = "cancel";
    constexpr uint32_t len = sizeof(command) - 1;
    unsigned char message[4 + len];
    message[0] = len & 0xff;
    message[1] = (len >> 8) & 0xff;
    message[2] = (len >> 16) & 0xff;
    message[3] = (len >> 24) & 0xff;
    memcpy(message + 4, command, len);

    ssize_t sent = send(fd, message, sizeof(message), MSG_NOSIGNAL | MSG_DONTWAIT);
    if (sent != static_cast<ssize_t>(sizeof(message))) {
        NEXTALK_WARN() << "Failed to send cancel command: " << strerror(errno);
    }
    close(fd);
}

InputContext *NextalkAddon::focusedContext() const {
    // 每个显示服务各有一个焦点。虚拟屏幕 (如 Xvfb) 里的程序连着桌面的 D-Bus 时，
    // 会和用户的窗口同时有焦点，最近获焦的不一定是用户正在用的。
    // 合成器中的 Wayland 窗口有焦点时以它为准；切到 XWayland 窗口后它会失去焦点。
    InputContext *wayland = nullptr;
    instance_->inputContextManager().foreachFocused([&wayland](InputContext *ic) {
        const auto *group = ic->focusGroup();
        if (group && group->display().rfind("wayland:", 0) == 0) {
            wayland = ic;
            return false;
        }
        return true;
    });
    return wayland ? wayland : instance_->mostRecentInputContext();
}

void NextalkAddon::clearTarget() {
    hasTarget_ = false;
    target_.unwatch();
    targetProgram_.clear();
}

bool NextalkAddon::rememberTarget() {
    clearTarget();
    auto *ic = focusedContext();
    if (!ic || !ic->hasFocus()) return false;
    hasTarget_ = true;
    target_ = ic->watch();
    targetProgram_ = ic->program();
    return true;
}

uint8_t NextalkAddon::commitText(const std::string &text, bool checkTarget) {
    auto *ic = focusedContext();
    if (text.empty() || !ic || !ic->hasFocus()) {
        NEXTALK_WARN() << "No focused input context";
        return REPLY_NO_FOCUS;
    }

    // 原上下文已被应用销毁时 (如网页刷新后重建输入框)，同一程序仍算没变
    if (checkTarget && hasTarget_) {
        auto *target = target_.get();
        if (target ? target != ic : targetProgram_ != ic->program()) {
            NEXTALK_WARN() << "Input target changed, text not committed";
            return REPLY_TARGET_CHANGED;
        }
    }

    // 模拟完整 IME 周期
    // Step 1: 设置 preedit
    ic->inputPanel().setClientPreedit(Text(text));
    ic->updatePreedit();
    NEXTALK_DEBUG() << "Set preedit";

    if (!ic->hasFocus()) {
        ic->inputPanel().setClientPreedit(Text(""));
        ic->updatePreedit();
        return REPLY_NO_FOCUS;
    }
    // Step 2: 提交文本
    ic->commitString(text);
    NEXTALK_DEBUG() << "Input committed, hasFocus=" << ic->hasFocus();

    // Step 3: 清空 preedit
    ic->inputPanel().setClientPreedit(Text(""));
    ic->updatePreedit();
    NEXTALK_DEBUG() << "Cleared preedit";
    return REPLY_COMMITTED;
}

} // namespace fcitx

FCITX_ADDON_FACTORY(fcitx::NextalkAddonFactory);
