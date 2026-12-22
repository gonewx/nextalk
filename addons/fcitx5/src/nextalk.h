/*
 * SPDX-FileCopyrightText: 2024 Nextalk Project
 * SPDX-License-Identifier: MIT
 *
 * Nextalk Fcitx5 Addon - 语音识别文本提交插件
 *
 * 功能：
 * - 监听 Unix Socket，接收语音识别结果，提交到当前焦点应用
 * - 记住录音开始时的输入位置，提交时已经改变则不提交
 * - 录音期间捕获 Esc，通知 Nextalk 取消本次语音输入
 *
 * SCP-002 极简架构：
 * - 移除快捷键监听 (改为系统快捷键 + --toggle 参数)
 * - 移除配置 Socket
 * - 只保留文本接收和上屏功能
 */

#ifndef _FCITX5_NEXTALK_NEXTALK_H_
#define _FCITX5_NEXTALK_NEXTALK_H_

#include <fcitx/addoninstance.h>
#include <fcitx/addonfactory.h>
#include <fcitx/addonmanager.h>
#include <fcitx/instance.h>
#include <fcitx-utils/eventdispatcher.h>
#include <fcitx-utils/handlertable.h>
#include <fcitx/event.h>
#include <fcitx/inputcontext.h>
#include <fcitx-utils/trackableobject.h>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <atomic>
#include <cstdint>
#include <sys/types.h>

namespace fcitx {

class NextalkAddon : public AddonInstance {
public:
    NextalkAddon(Instance *instance);
    ~NextalkAddon() override;

    // 记住当前有焦点的输入上下文，覆盖上一次记录。没有焦点时清除记录并返回 false
    bool rememberTarget();

    // 提交文本到当前焦点的输入上下文，返回给应用的回复：3 已提交，2 没有焦点，
    // 4 目标已变 (仅在 checkTarget 为 true 时)
    uint8_t commitText(const std::string &text, bool checkTarget);

private:
    // 用户正在使用的输入上下文，可能为空或没有焦点
    InputContext *focusedContext() const;
    void clearTarget();

    // ===== Socket 服务器 (接收识别文本) =====
    void startSocketListener();
    void stopSocketListener();
    void socketListenerLoop();
    void handleClient(int clientFd);
    std::string getSocketPath() const;

    // ===== Esc 取消 =====
    void handleKeyEvent(KeyEvent &keyEvent);
    bool isRecordingActive() const;
    void sendCancelCommand() const;

    // 录音期间的 Esc 按键监听 (析构时自动注销)
    std::unique_ptr<HandlerTableEntry<EventHandler>> keyEventWatcher_;
    // 已吞掉 Esc 按下，需同时吞掉对应的释放事件，避免应用收到孤立的 KeyRelease
    bool swallowEscRelease_{false};

    // 录音开始时的目标，只在主线程访问，随连接断开清除
    TrackableObjectReference<InputContext> target_;
    // 上下文被应用销毁后，用程序名判断是不是同一个程序
    std::string targetProgram_;
    bool hasTarget_{false};

    Instance *instance_;
    EventDispatcher dispatcher_;

    // 文本接收 Socket
    std::thread listenerThread_;
    std::atomic<bool> running_{false};
    // 监听线程拥有并关闭描述符；主线程只在锁内 shutdown 唤醒阻塞调用。
    std::mutex socketMutex_;
    int serverFd_{-1};
    int clientFd_{-1};
    // 本实例绑定的 socket 文件身份，退出时仅删除自己创建的文件，
    // 避免 `fcitx5 -r` 新旧实例交替时旧实例误删新实例的 socket
    dev_t socketDev_{0};
    ino_t socketIno_{0};
};

class NextalkAddonFactory : public AddonFactory {
public:
    AddonInstance *create(AddonManager *manager) override {
        return new NextalkAddon(manager->instance());
    }
};

} // namespace fcitx

#endif // _FCITX5_NEXTALK_NEXTALK_H_
