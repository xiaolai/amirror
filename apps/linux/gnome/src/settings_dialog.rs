//! Native Libadwaita `AdwPreferencesDialog` with honest Wayland & Flatpak fail-closed rows.

use crate::model::AppPreferences;
use crate::spina_i18n;
use gtk4 as gtk;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::RefCell;
use std::rc::Rc;

pub fn present_preferences_dialog(
    parent: &impl IsA<gtk::Widget>,
    prefs: Rc<RefCell<AppPreferences>>,
    can_send_image: bool,
    on_change: impl Fn() + 'static,
    on_send_image: impl Fn() + 'static,
) -> (adw::PreferencesDialog, gtk::Button) {
    let dialog = adw::PreferencesDialog::builder()
        .title(spina_i18n::gettext("menu_preferences"))
        .content_width(540)
        .content_height(640)
        .build();

    let on_change = Rc::new(on_change);

    // Page 1: Mirroring
    let mirror_page = adw::PreferencesPage::builder()
        .title(spina_i18n::gettext("settings_section_mirroring"))
        .icon_name("display-projector-symbolic")
        .build();

    let stream_group = adw::PreferencesGroup::builder()
        .title(spina_i18n::gettext("settings_section_video_audio"))
        .description(spina_i18n::gettext("settings_saved_per_device"))
        .build();

    let quality_list = gtk::StringList::new(&[
        spina_i18n::gettext("settings_quality_low_bw"),
        spina_i18n::gettext("settings_quality_balanced"),
        spina_i18n::gettext("settings_quality_high_q"),
        spina_i18n::gettext("settings_quality_native"),
    ]);
    let quality_row = adw::ComboRow::builder()
        .title(spina_i18n::gettext("settings_video_quality"))
        .model(&quality_list)
        .selected(prefs.borrow().video_quality_index())
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        quality_row.connect_selected_notify(move |row| {
            prefs.borrow_mut().set_video_quality_index(row.selected());
            on_change();
        });
    }

    let fps_list = gtk::StringList::new(&["30 fps", "60 fps", "120 fps"]);
    let fps_row = adw::ComboRow::builder()
        .title(spina_i18n::gettext("settings_fps"))
        .model(&fps_list)
        .selected(prefs.borrow().fps_index())
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        fps_row.connect_selected_notify(move |row| {
            prefs.borrow_mut().set_fps_index(row.selected());
            on_change();
        });
    }

    let audio_row = adw::SwitchRow::builder()
        .title(spina_i18n::gettext("settings_audio"))
        .subtitle(spina_i18n::gettext("settings_audio_subtitle"))
        .active(prefs.borrow().audio_enabled)
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        audio_row.connect_active_notify(move |row| {
            let active = row.is_active();
            prefs.borrow_mut().audio_enabled = active;
            if !active {
                crate::core_ffi::pipewire_audio_stop();
            }
            on_change();
        });
    }

    let reconnect_row = adw::SwitchRow::builder()
        .title(spina_i18n::gettext("settings_auto_reconnect_short"))
        .subtitle(spina_i18n::gettext("settings_auto_reconnect"))
        .active(prefs.borrow().auto_reconnect)
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        reconnect_row.connect_active_notify(move |row| {
            prefs.borrow_mut().auto_reconnect = row.is_active();
            on_change();
        });
    }

    let awake_row = adw::SwitchRow::builder()
        .title(spina_i18n::gettext("settings_keep_awake"))
        .subtitle(spina_i18n::gettext("settings_keep_awake_desc"))
        .active(prefs.borrow().keep_phone_screen_awake)
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        awake_row.connect_active_notify(move |row| {
            prefs.borrow_mut().keep_phone_screen_awake = row.is_active();
            on_change();
        });
    }

    let hid_row = adw::SwitchRow::builder()
        .title(spina_i18n::gettext("settings_direct_hid_label"))
        .subtitle(spina_i18n::gettext("settings_direct_hid_desc"))
        .active(prefs.borrow().direct_hid_mode)
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        hid_row.connect_active_notify(move |row| {
            prefs.borrow_mut().direct_hid_mode = row.is_active();
            on_change();
        });
    }

    stream_group.add(&quality_row);
    stream_group.add(&fps_row);
    stream_group.add(&audio_row);
    stream_group.add(&reconnect_row);
    stream_group.add(&awake_row);
    stream_group.add(&hid_row);
    mirror_page.add(&stream_group);

    let clip_group = adw::PreferencesGroup::builder()
        .title(spina_i18n::gettext("settings_section_clipboard_privacy"))
        .description(spina_i18n::gettext("clipboard_privacy_note"))
        .build();

    let clip_modes = gtk::StringList::new(&[
        spina_i18n::gettext("settings_clipboard_off"),
        spina_i18n::gettext("settings_clipboard_text_only"),
        spina_i18n::gettext("settings_clipboard_text_images"),
    ]);
    let clip_row = adw::ComboRow::builder()
        .title(spina_i18n::gettext("settings_clipboard_focused_mode"))
        .subtitle(spina_i18n::gettext("settings_clipboard_focused_desc"))
        .model(&clip_modes)
        .selected(prefs.borrow().clipboard_mode_index())
        .build();
    {
        let prefs = Rc::clone(&prefs);
        let on_change = Rc::clone(&on_change);
        clip_row.connect_selected_notify(move |row| {
            prefs.borrow_mut().set_clipboard_mode_index(row.selected());
            on_change();
        });
    }

    let wayland_clip_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_clipboard_bg_sync"))
        .subtitle(spina_i18n::gettext("wayland_clipboard_notice"))
        .build();
    wayland_clip_row.add_prefix(&gtk::Image::from_icon_name("dialog-warning-symbolic"));
    let fail_closed_badge = gtk::Label::builder().label(spina_i18n::gettext("settings_clipboard_focused_only_badge")).build();
    fail_closed_badge.add_css_class("caption");
    fail_closed_badge.add_css_class("dim-label");
    wayland_clip_row.add_suffix(&fail_closed_badge);

    let send_image_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_clipboard_image_title"))
        .subtitle(spina_i18n::gettext("settings_clipboard_image_hint"))
        .build();
    send_image_row.add_prefix(&gtk::Image::from_icon_name("image-x-generic-symbolic"));
    let send_image_btn = gtk::Button::builder()
        .label(spina_i18n::gettext("mirror_send_image"))
        .valign(gtk::Align::Center)
        .sensitive(can_send_image)
        .build();
    send_image_btn.add_css_class("pill");
    let on_send_image = Rc::new(on_send_image);
    {
        let on_send_image = Rc::clone(&on_send_image);
        send_image_btn.connect_clicked(move |_| {
            on_send_image();
        });
    }
    send_image_row.add_suffix(&send_image_btn);

    let wayland_hotkey_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_wayland_hotkey_title"))
        .subtitle(spina_i18n::gettext("wayland_shortcuts_notice"))
        .build();
    wayland_hotkey_row.add_prefix(&gtk::Image::from_icon_name("preferences-desktop-keyboard-shortcuts-symbolic"));
    let hotkey_badge = gtk::Label::builder().label(spina_i18n::gettext("settings_portal_required_badge")).build();
    hotkey_badge.add_css_class("caption");
    hotkey_badge.add_css_class("dim-label");
    wayland_hotkey_row.add_suffix(&hotkey_badge);

    clip_group.add(&clip_row);
    clip_group.add(&send_image_row);
    clip_group.add(&wayland_clip_row);
    clip_group.add(&wayland_hotkey_row);
    mirror_page.add(&clip_group);

    let notify_group = adw::PreferencesGroup::builder()
        .title(spina_i18n::gettext("settings_section_updates_support"))
        .build();

    let updates_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_updates_row_title"))
        .subtitle(spina_i18n::gettext("settings_updates_managed_notice"))
        .build();
    updates_row.add_prefix(&gtk::Image::from_icon_name("software-update-available-symbolic"));

    let diag_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_diagnostics"))
        .subtitle(spina_i18n::gettext("settings_diagnostics_desc"))
        .build();
    let diag_btn = gtk::Button::builder().label(spina_i18n::gettext("common_export_short")).valign(gtk::Align::Center).build();
    diag_btn.add_css_class("pill");
    {
        let parent_win = parent.downgrade();
        diag_btn.connect_clicked(move |_| {
            if let Some(w) = parent_win.upgrade() {
                let _ = WidgetExt::activate_action(&w, "win.export-diagnostics", None);
            }
        });
    }
    diag_row.add_suffix(&diag_btn);

    let reset_row = adw::ActionRow::builder()
        .title(spina_i18n::gettext("settings_reset_title"))
        .subtitle(spina_i18n::gettext("settings_reset_desc"))
        .build();
    let reset_btn = gtk::Button::builder().label(spina_i18n::gettext("common_reset_short")).valign(gtk::Align::Center).build();
    reset_btn.add_css_class("destructive-action");
    reset_btn.add_css_class("pill");
    {
        let parent_win = parent.downgrade();
        let dlg_weak = dialog.downgrade();
        reset_btn.connect_clicked(move |_| {
            if let Some(d) = dlg_weak.upgrade() { d.close(); }
            if let Some(w) = parent_win.upgrade() {
                let _ = WidgetExt::activate_action(&w, "win.reset-settings", None);
            }
        });
    }
    reset_row.add_suffix(&reset_btn);

    notify_group.add(&updates_row);
    notify_group.add(&diag_row);
    notify_group.add(&reset_row);
    mirror_page.add(&notify_group);

    dialog.add(&mirror_page);
    dialog.present(Some(parent));
    (dialog, send_image_btn)
}
