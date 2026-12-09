/*
 * Copyright (C) 2026 Fiona Preroll
 *
 * This program is free software: you can redistribute it and/or modify it under
 * the terms of the GNU General Public License as published by the Free Software
 * Foundation, either version 3 of the License, or (at your option) any later
 * version. See http://www.gnu.org/copyleft/gpl.html the full text of the
 * license.
 */

/* Small modal window that records a key combination.
 *
 * This is deliberately a separate Gtk.Window that is not added to the
 * application: application accelerators are handled in the capture phase of
 * every application window, so inside one of them pressing e.g. Ctrl+S would
 * save the document instead of being recorded as the new shortcut. */
public class ShortcutCaptureWindow : Adw.Window
{
    /* Emitted with the new accelerator, or "" if the shortcut was disabled */
    public signal void shortcut_selected (string accelerator);

    private string action_name;
    private Gtk.Label error_label;

    public ShortcutCaptureWindow (Gtk.Window? parent, string title, string action_name)
    {
        this.action_name = action_name;

        this.title = title;
        transient_for = parent;
        modal = true;
        resizable = false;
        default_width = 420;

        var header = new Adw.HeaderBar ();
        header.show_start_title_buttons = false;
        header.show_end_title_buttons = false;
        var cancel_button = new Gtk.Button.with_mnemonic (_("_Cancel"));
        cancel_button.clicked.connect (() => close ());
        header.pack_start (cancel_button);

        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 12);
        box.margin_top = 24;
        box.margin_bottom = 24;
        box.margin_start = 24;
        box.margin_end = 24;

        var icon = new Gtk.Image.from_icon_name ("input-keyboard-symbolic");
        icon.pixel_size = 64;
        icon.add_css_class ("dim-label");
        box.append (icon);

        /* Shortcut capture window: Main instruction */
        var label = new Gtk.Label (_("Press the new keyboard shortcut"));
        label.add_css_class ("title-4");
        label.wrap = true;
        box.append (label);

        /* Shortcut capture window: Hint below the main instruction */
        var hint = new Gtk.Label (_("Press Esc to cancel or Backspace to disable the shortcut."));
        hint.add_css_class ("dim-label");
        hint.wrap = true;
        hint.justify = Gtk.Justification.CENTER;
        box.append (hint);

        error_label = new Gtk.Label ("");
        error_label.add_css_class ("error");
        error_label.wrap = true;
        error_label.justify = Gtk.Justification.CENTER;
        error_label.visible = false;
        box.append (error_label);

        var toolbar_view = new Adw.ToolbarView ();
        toolbar_view.add_top_bar (header);
        toolbar_view.content = box;
        content = toolbar_view;

        var key_controller = new Gtk.EventControllerKey ();
        key_controller.propagation_phase = Gtk.PropagationPhase.CAPTURE;
        key_controller.key_pressed.connect (key_pressed_cb);
        /* Gtk.ShortcutManager also has an add_controller (), so pick the widget one */
        ((Gtk.Widget) this).add_controller (key_controller);
    }

    private static bool is_modifier_key (uint keyval)
    {
        switch (keyval)
        {
        case Gdk.Key.Shift_L:
        case Gdk.Key.Shift_R:
        case Gdk.Key.Control_L:
        case Gdk.Key.Control_R:
        case Gdk.Key.Alt_L:
        case Gdk.Key.Alt_R:
        case Gdk.Key.Meta_L:
        case Gdk.Key.Meta_R:
        case Gdk.Key.Super_L:
        case Gdk.Key.Super_R:
        case Gdk.Key.Hyper_L:
        case Gdk.Key.Hyper_R:
        case Gdk.Key.Caps_Lock:
        case Gdk.Key.Shift_Lock:
        case Gdk.Key.Num_Lock:
        case Gdk.Key.ISO_Level3_Shift:
        case Gdk.Key.ISO_Level5_Shift:
            return true;
        default:
            return false;
        }
    }

    private void show_error (string message)
    {
        error_label.label = message;
        error_label.visible = true;
    }

    private bool key_pressed_cb (Gtk.EventControllerKey controller, uint keyval, uint keycode, Gdk.ModifierType state)
    {
        var mods = state & Gtk.accelerator_get_default_mod_mask ();
        var key = Gdk.keyval_to_lower (keyval);

        /* Shift+Tab is reported as ISO_Left_Tab */
        if (key == Gdk.Key.ISO_Left_Tab)
            key = Gdk.Key.Tab;

        /* Wait for the actual key while only modifiers are held down */
        if (is_modifier_key (key))
            return true;

        if (mods == 0 && key == Gdk.Key.Escape)
        {
            close ();
            return true;
        }

        if (mods == 0 && key == Gdk.Key.BackSpace)
        {
            shortcut_selected ("");
            close ();
            return true;
        }

        if (!Gtk.accelerator_valid (key, mods))
        {
            /* Shortcut capture window: Error shown when the pressed key can't be used */
            show_error (_("This key can not be used as a shortcut."));
            return true;
        }

        /* Application shortcuts take precedence over text entry, so a plain
         * letter, digit or space would break typing everywhere */
        if ((mods & ~Gdk.ModifierType.SHIFT_MASK) == 0)
        {
            var c = (unichar) Gdk.keyval_to_unicode (key);
            if (c != 0 && c.isprint ())
            {
                /* Shortcut capture window: Error shown when a printable key is pressed without Ctrl/Alt */
                show_error (_("Letters, digits and the space bar need to be combined with Ctrl or Alt."));
                return true;
            }
        }

        var accelerator = Gtk.accelerator_name (key, mods);
        var app = GLib.Application.get_default () as Gtk.Application;
        if (app != null)
        {
            foreach (var other_action in app.get_actions_for_accel (accelerator))
            {
                if (other_action != action_name)
                {
                    /* Shortcut capture window: Error shown when the shortcut is already in use. %s is replaced with the shortcut, e.g. “Ctrl+S” */
                    show_error (_("%s is already used by another action.").printf (Gtk.accelerator_get_label (key, mods)));
                    return true;
                }
            }
        }

        shortcut_selected (accelerator);
        close ();
        return true;
    }
}
