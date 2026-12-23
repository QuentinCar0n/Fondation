using Fondation.App.Commands;
using Fondation.App.Controls;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>The menus of the Mac's menu bar under one button, with the keys in use now.</summary>
internal static class MenuBuilder
{
    public static MenuFlyout Build(AppServices services)
    {
        var menu = new MenuFlyout();
        foreach (var m in services.Registry.Menus)
        {
            var sub = new MenuFlyoutSubItem { Text = m.Title }.Id("fd.menu." + m.Id);
            Add(services, sub.Items, m.Items);
            menu.Items.Add(sub);
        }
        return menu;
    }

    /// <summary>An item nobody handles is disabled, and one of the help is left out (its address is a placeholder).</summary>
    public static void Add(AppServices services, IList<MenuFlyoutItemBase> into, IReadOnlyList<MenuEntry> entries)
    {
        foreach (var e in entries)
        {
            if (e.IsSeparator)
            {
                if (into.Count > 0 && into[^1] is not MenuFlyoutSeparator) into.Add(new MenuFlyoutSeparator());
                continue;
            }
            if (e.Items is { } children)
            {
                var sub = new MenuFlyoutSubItem { Text = e.Title };
                Add(services, sub.Items, children);
                into.Add(sub);
                continue;
            }
            var id = e.Command!;
            var can = services.Commands.CanRun(id);
            if (!can && AppMenus.HiddenWithoutHandler(id)) continue;
            var item = new MenuFlyoutItem { Text = e.Title, IsEnabled = can, KeyboardAcceleratorTextOverride = e.FixedKey ?? services.Keys.Hint(id) ?? "" }.Id("fd.menu." + id);
            item.Click += (_, _) => services.Commands.Run(id);
            into.Add(item);
        }
        if (into.Count > 0 && into[^1] is MenuFlyoutSeparator last) into.Remove(last);
    }
}
