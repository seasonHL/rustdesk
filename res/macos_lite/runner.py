"""Generate the macOS runner's AppKit setup at build time in place of ibtool."""

import json
import xml.etree.ElementTree as ET


def generate_runner(runner, output):
    # The original @main handles --mcp before entering AppKit. Only substitute
    # NSApplicationMain in the staged copy and keep the window's real awakeFromNib.
    delegate = (runner / 'AppDelegate.swift').read_text()
    launch = 'exit(NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv))'
    if delegate.count(launch) != 1:
        raise RuntimeError('Unexpected AppDelegate.main, check the macOS runner')
    xib = ET.parse(runner / 'Base.lproj/MainMenu.xib')
    rect = xib.find('./objects/window/rect[@key="contentRect"]')
    lines = ['let app = NSApplication.shared', 'let delegate = AppDelegate()',
             'app.delegate = delegate']

    def string(value):
        return json.dumps(value, ensure_ascii=False)

    def menu(node):
        var = f'menu{len(lines)}'
        lines.append(f'let {var} = NSMenu(title: {string(node.get("title"))})')
        system = {'main': 'app.mainMenu', 'apple': 'delegate.applicationMenu',
                  'services': 'app.servicesMenu', 'window': 'app.windowsMenu',
                  'help': 'app.helpMenu'}.get(node.get('systemMenu'))
        if system:
            lines.append(f'{system} = {var}')
        for item in node.findall('./items/menuItem'):
            if item.get('isSeparatorItem') == 'YES':
                lines.append(f'{var}.addItem(.separator())')
                continue
            action = item.find('./connections/action')
            selector = 'nil' if action is None else f'NSSelectorFromString({string(action.get("selector"))})'
            title = string(item.get('title', ''))
            key = string(item.get('keyEquivalent', ''))
            used = item.get('tag') or item.find('modifierMask') is not None or item.find('menu') is not None
            ref = f'item{len(lines)}' if used else '_'
            lines.append(f'let {ref} = {var}.addItem(withTitle: {title}, action: {selector}, keyEquivalent: {key})')
            if item.get('tag'):
                lines.append(f'{ref}.tag = {int(item.get("tag"))}')
            mask = item.find('modifierMask')
            if mask is not None:
                flags = ', '.join('.' + k for k, v in mask.items() if v == 'YES')
                lines.append(f'{ref}.keyEquivalentModifierMask = [{flags}]')
            child = item.find('menu')
            if child is not None:
                lines.append(f'{ref}.submenu = {menu(child)}')

        return var

    menu(xib.find('./objects/menu'))
    lines.append(f'''let window = MainFlutterWindow(
        contentRect: NSRect(x: 0, y: 0, width: {int(rect.get("width"))}, height: {int(rect.get("height"))}),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    delegate.mainFlutterWindow = window
    window.center()
    window.awakeFromNib()
    window.makeKeyAndOrderFront(nil)
    withExtendedLifetime((delegate, window)) {{ app.run() }}''')
    output.write_text(delegate.replace(launch, '\n        '.join(lines)))
