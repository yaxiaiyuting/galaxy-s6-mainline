/* G9209: 修 "OSK 打开时点输入法切换 → 桌面崩"
 *
 * GNOME Shell 43 的 ui/keyboard.js:
 *   maybeHandleEvent(event) {
 *       if (!this._keyboard) return false;
 *       const actor = global.stage.get_event_actor(event);      // ← 可能返回 null
 *       if (Main.layoutManager.keyboardBox.contains(actor) ||   // ← contains(null) 抛异常
 *           !!actor._extendedKeys || !!actor.extendedKey) { ... }
 *       return false;
 *   }
 *
 * 点托盘里的输入法切换按钮时，OSK 正在关闭/销毁，事件对应的 actor 已经不在了，
 * get_event_actor() 返回 null ⇒ contains(null) 抛
 * "Argument descendant may not be null"。
 * 异常从 vfunc_captured_event（unlockDialog.js:629 / 桌面）逃出，GJS 无法捕获
 * ⇒ gnome-shell 直接退出 ⇒ 回到 GDM 登录界面（用户看到"桌面崩了"）。
 *
 * 修法：包一层，actor 为 null 时直接返回 false，行为与原版一致。
 */
'use strict';

const Keyboard = imports.ui.keyboard;

let _original = null;

class ImeGuardExtension {
    enable() {
        const proto = Keyboard.Keyboard.prototype;

        if (_original === null)
            _original = proto.maybeHandleEvent;

        proto.maybeHandleEvent = function (event) {
            let actor;
            try {
                actor = global.stage.get_event_actor(event);
            } catch (e) {
                actor = null;
            }
            if (!actor)
                return false;       /* 关键：不再把 null 传给 contains() */
            return _original.call(this, event);
        };

        log('[kbd-ime-guard] enabled');
    }

    disable() {
        if (_original !== null) {
            Keyboard.Keyboard.prototype.maybeHandleEvent = _original;
            _original = null;
        }
        log('[kbd-ime-guard] disabled');
    }
}

function init() {
    return new ImeGuardExtension();
}
