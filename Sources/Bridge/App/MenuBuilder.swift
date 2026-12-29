import AppKit

@MainActor
enum MenuBuilder {
    static func install(target: AppDelegate) {
        let main = NSMenu()

        // App menu
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(BridgeBrand.appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item(.openSettings, target: target))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(BridgeBrand.appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(BridgeBrand.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu(appMenu, title: BridgeBrand.appName))

        // File
        let file = NSMenu(title: "File")
        file.addItem(item(.newTab, target: target))
        file.addItem(item(.newClaudeTab, target: target))
        file.addItem(item(.newWindow, target: target))
        file.addItem(.separator())
        file.addItem(item(.closeTab, target: target))
        let closeWin = file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeWin.keyEquivalentModifierMask = [.command, .shift]
        main.addItem(submenu(file, title: "File"))

        // Edit
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(item(.clearTerminal, target: target))
        main.addItem(submenu(edit, title: "Edit"))

        // View
        let view = NSMenu(title: "View")
        view.addItem(item(.toggleTabLayout, target: target))
        view.addItem(item(.toggleRichInput, target: target))
        view.addItem(item(.toggleActivity, target: target))
        view.addItem(item(.toggleToolCalls, target: target))
        view.addItem(item(.togglePinOnTop, target: target))
        view.addItem(.separator())
        view.addItem(item(.zoomIn, target: target))
        view.addItem(item(.zoomOut, target: target))
        view.addItem(item(.zoomReset, target: target))
        view.addItem(.separator())
        let fs = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        main.addItem(submenu(view, title: "View"))

        // Tabs & Panes
        let tabs = NSMenu(title: "Tabs")
        tabs.addItem(item(.nextTab, target: target))
        tabs.addItem(item(.previousTab, target: target))
        tabs.addItem(item(.renameTab, target: target))
        tabs.addItem(.separator())
        for a in [BridgeAction.selectTab1, .selectTab2, .selectTab3, .selectTab4, .selectTab5, .selectTab6, .selectTab7, .selectTab8, .selectTab9] {
            tabs.addItem(item(a, target: target))
        }
        tabs.addItem(.separator())
        tabs.addItem(item(.splitRight, target: target))
        tabs.addItem(item(.splitDown, target: target))
        tabs.addItem(item(.nextPane, target: target))
        tabs.addItem(item(.previousPane, target: target))
        tabs.addItem(item(.togglePaneZoom, target: target))
        main.addItem(submenu(tabs, title: "Tabs"))

        // Window
        let window = NSMenu(title: "Window")
        window.addItem(item(.toggleHotkeyWindow, target: target))
        window.addItem(withTitle: "Remote…", action: #selector(AppDelegate.showRemote(_:)), keyEquivalent: "").target = target
        window.addItem(.separator())
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        main.addItem(submenu(window, title: "Window"))
        NSApp.windowsMenu = window

        // Help
        let help = NSMenu(title: "Help")
        help.addItem(item(.showKeybindings, target: target))
        help.addItem(withTitle: "Open Config Folder", action: #selector(AppDelegate.openSettingsFolder(_:)), keyEquivalent: "").target = target
        help.addItem(.separator())
        help.addItem(withTitle: "\(BridgeBrand.vendor) — ugomedia.ca", action: #selector(AppDelegate.openWebsite(_:)), keyEquivalent: "").target = target
        main.addItem(submenu(help, title: "Help"))
        NSApp.helpMenu = help

        NSApp.mainMenu = main
    }

    private static func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(_ action: BridgeAction, target: AppDelegate) -> NSMenuItem {
        let item = NSMenuItem(title: action.title, action: #selector(AppDelegate.performMenuAction(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = action.rawValue
        if let combo = Keybindings.shared.combo(for: action) {
            item.keyEquivalent = combo.keyEquivalent
            item.keyEquivalentModifierMask = combo.modifiers
        }
        return item
    }
}
