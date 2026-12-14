// Quick settings Auto Rotate switch for the Xiaomi Mi Pad 5 Pro.
//
// gnome-shell ships this switch already (js/ui/status/autoRotate.js), but it is
// only visible when mutter reports "panel-orientation-managed", and mutter
// derives that from the seat's touch-mode, i.e. from a SW_TABLET_MODE switch.
// The Mi Pad 5 Pro is a slate: its device tree exposes SW_LID and the keys
// only, so touch-mode is never set, mutter never manages the panel orientation
// and the built-in switch stays hidden. Auto-rotation on this device runs
// through elish-autorotate instead.
//
// This extension adds the same switch with the same semantics as GNOME's own:
// it reads and writes org.gnome.settings-daemon.peripherals.touchscreen
// orientation-lock and nothing else, so the setting stays the single source of
// truth for mutter and for elish-autorotate. If mutter ever starts managing the
// panel (a kernel or mutter change that reports touch-mode), the built-in
// switch appears and this one hides itself to avoid a duplicate.

import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as SystemActions from 'resource:///org/gnome/shell/misc/systemActions.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import {QuickToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const ORIENTATION_SCHEMA = 'org.gnome.settings-daemon.peripherals.touchscreen';
const ORIENTATION_LOCK = 'orientation-lock';
const ICON_ALLOWED = 'rotation-allowed-symbolic';
const ICON_LOCKED = 'rotation-locked-symbolic';

// Reuse gnome-shell's own translation of the label ("自动旋转" in zh_CN) instead
// of shipping an untranslated duplicate of the same string.
const _ = text => GLib.dgettext('gnome-shell', text);

const RotationToggle = GObject.registerClass(
class RotationToggle extends QuickToggle {
    _init(settings, systemActions) {
        super._init({
            title: _('Auto Rotate'),
        });

        this._settings = settings;
        this._checkedId = 0;
        this._visibleBinding = null;

        // orientation-lock=true means "do not rotate", so the switch is checked
        // when rotation is allowed. Two-way binding: the switch writes the key
        // and outside changes (gsettings, another session) update the switch.
        this._settings.bind(ORIENTATION_LOCK, this, 'checked',
            Gio.SettingsBindFlags.INVERT_BOOLEAN);

        this._syncIcon();
        this._checkedId = this.connect('notify::checked', () => this._syncIcon());
        this.connect('clicked', () => this._toggle());

        // GNOME's built-in toggle owns the panel once mutter reports
        // panel-orientation-managed; hide ours in that case.
        this._visibleBinding = systemActions.bind_property('can-lock-orientation',
            this, 'visible',
            GObject.BindingFlags.INVERT_BOOLEAN | GObject.BindingFlags.SYNC_CREATE);
    }

    _syncIcon() {
        this.iconName = this.checked ? ICON_ALLOWED : ICON_LOCKED;
    }

    _toggle() {
        // Flip from the current value instead of from this.checked, exactly like
        // shell's SystemActions.activateLockOrientation() does.
        const locked = this._settings.get_boolean(ORIENTATION_LOCK);
        this._settings.set_boolean(ORIENTATION_LOCK, !locked);
    }

    destroy() {
        if (this._checkedId) {
            this.disconnect(this._checkedId);
            this._checkedId = 0;
        }
        if (this._visibleBinding) {
            this._visibleBinding.unbind();
            this._visibleBinding = null;
        }
        this._settings = null;
        super.destroy();
    }
});

const Indicator = GObject.registerClass(
class Indicator extends SystemIndicator {
    _init(settings, systemActions) {
        super._init();
        this.quickSettingsItems.push(new RotationToggle(settings, systemActions));
    }

    // quickSettings.js' SystemIndicator has no destroy(): addExternalIndicator()
    // parents the items to the quick settings menu, not to this actor, so the
    // items outlive the indicator and keep their key binding unless they are
    // destroyed here.
    destroy() {
        for (const item of this.quickSettingsItems)
            item.destroy();
        this.quickSettingsItems = [];
        super.destroy();
    }
});

export default class AutoRotateExtension extends Extension {
    enable() {
        this._settings = new Gio.Settings({schema_id: ORIENTATION_SCHEMA});
        this._indicator = new Indicator(this._settings, SystemActions.getDefault());
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        this._indicator?.destroy();
        this._indicator = null;
        this._settings = null;
    }
}
