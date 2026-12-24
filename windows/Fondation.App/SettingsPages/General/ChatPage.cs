using Fondation.App.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Chat (ChatSettingsPage). The simple interface has "Send with" only.</summary>
public sealed partial class ChatPage : UserControl
{
    private const string Send = "pref.chat.sendShortcut", FollowUp = "pref.chat.followUpBehavior";

    public ChatPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        var composer = new SettingsSection(rows.Advanced ? Texts.ChatPrefs_Composer : Texts.ChatPrefs_Keyboard)
        {
            rows.Pick(Send, rows.Advanced ? Texts.ChatPrefs_Send : Texts.ChatPrefs_SendWith, Texts.ChatPrefs_SendDetail,
                [new("enter", Texts.ChatPrefs_Enter), new("cmdEnter", Texts.ChatPrefs_CtrlEnter)], width: 160),
        };
        if (!rows.Advanced) { Content = composer; return; }
        composer.Add(rows.Pick("pref.chat.modelPicker", Texts.ChatPrefs_Picker, Texts.ChatPrefs_PickerDetail,
            [new("full", Texts.ChatPrefs_Full), new("minimal", Texts.ChatPrefs_Minimal)], reset: Texts.ChatPrefs_PickerReset, width: 160));
        composer.Add(rows.Pick("pref.chat.modelChipLabel", Texts.ChatPrefs_Label, Texts.ChatPrefs_LabelDetail,
            [new("full", Texts.ChatPrefs_Full), new("compact", Texts.Look_Compact), new("icon", Texts.ChatPrefs_LabelIcon)], reset: Texts.ChatPrefs_LabelReset, width: 160));
        composer.Add(SettingsStackRow.Advanced(rows.Switch("pref.chat.showSkillsInSlashMenu", Texts.ChatPrefs_Skills, Texts.ChatPrefs_SkillsDetail)));
        Content = Kit.Column(0, composer, FollowUps(rows),
            new SettingsSection(Texts.ChatPrefs_Subagents)
            {
                rows.Pick("pref.chat.openSubagentsIn", Texts.ChatPrefs_OpenIn, Texts.ChatPrefs_OpenInDetail, [new("panel", Texts.ChatPrefs_Panel), new("main", Texts.ChatPrefs_Main)], width: 160),
            },
            new SettingsSection(Texts.ChatPrefs_Activity)
            {
                rows.Pick("pref.chat.toolCalls", Texts.ChatPrefs_Tools, Texts.ChatPrefs_ToolsDetail,
                    [new("showAll", Texts.ChatPrefs_ShowAll), new("hideSuccessful", Texts.ChatPrefs_HideOk), new("zen", Texts.ChatPrefs_Zen)], reset: Texts.ChatPrefs_ToolsReset, width: 160),
            },
            new SettingsSection(Texts.ChatPrefs_Reader)
            {
                rows.Pick("pref.chat.srAnnouncements", Texts.ChatPrefs_Announce, Texts.ChatPrefs_AnnounceDetail,
                    [new("off", Texts.ChatPrefs_Off), new("status", Texts.ChatPrefs_Status), new("statusAndMessages", Texts.ChatPrefs_Messages), new("everything", Texts.ChatPrefs_Everything)], width: 192),
                rows.Switch("pref.chat.srWindowTitle", Texts.ChatPrefs_Window, Texts.ChatPrefs_WindowDetail, reset: Texts.ChatPrefs_WindowReset),
            });
    }

    /// <summary>FollowUpSettingsRows: the second row only when the first says Ask.</summary>
    private static Border FollowUps(Rows rows)
    {
        var send = rows.Text(Send);
        // The two sentences name a key that depends on "Send shortcut".
        return Rows.Live(send, (now, _) =>
        {
            var keys = now == "cmdEnter" ? Texts.ChatPrefs_KeysCtrl : Texts.ChatPrefs_KeysEnter;
            var mode = rows.Daemon("follow_up_mode", "auto");
            return new SettingsSection(Texts.ChatPrefs_FollowUps)
            {
                rows.Pick(mode, Texts.ChatPrefs_Running, Texts.ChatPrefs_RunningDetail.Fill(("keys", keys)),
                    [new("auto", Texts.ChatPrefs_RunAuto), new("ask", Texts.ChatPrefs_RunAsk), new("queue", Texts.ChatPrefs_RunQueue), new("steer", Texts.ChatPrefs_RunSteer)], width: 160).Id("fd.settings.chat.followUpMode"),
                Rows.When(rows.Pick(FollowUp, Texts.ChatPrefs_Behavior, Texts.ChatPrefs_BehaviorDetail.Fill(("keys", keys)),
                    [new("steer", Texts.ChatPrefs_Steer), new("queue", Texts.ChatPrefs_Queue)], width: 160), mode, () => mode.Get() == "ask"),
            };
        });
    }
}

/// <summary>Settings > Diffs and pull requests (DiffsSettingsPage).</summary>
public sealed partial class DiffsPage : UserControl
{
    public DiffsPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        Content = Kit.Column(0,
            new SettingsSection(Texts.Diffs_Title)
            {
                rows.Pick("pref.diff.layout", Texts.Diffs_Layout, Texts.Diffs_LayoutDetail, [new("stacked", Texts.Diffs_Stacked), new("split", Texts.Diffs_Split)], reset: Texts.Diffs_LayoutReset, width: 160),
                rows.Switch("pref.diff.hideWhitespace", Texts.Diffs_Whitespace, Texts.Diffs_WhitespaceDetail, Texts.Diffs_WhitespaceName),
                rows.Pick("pref.diff.fileState", Texts.Diffs_State, Texts.Diffs_StateDetail, [new("collapsed", Texts.Diffs_Collapsed), new("expanded", Texts.Diffs_Expanded)], reset: Texts.Diffs_StateReset, width: 160),
                rows.Pick("pref.diff.colors", Texts.Diffs_Colors, Texts.Diffs_ColorsDetail,
                    [new("red-green", Texts.Diffs_RedGreen, Dots: [0xEF4444, 0x22C55E]), new("blue-orange", Texts.Diffs_BlueOrange, Dots: [0xF97316, 0x3B82F6])], width: 160),
            },
            new SettingsSection(Texts.Diffs_PullRequests)
            {
                rows.Switch("pref.pr.openPanelsProactively", Texts.Diffs_Proactive, Texts.Diffs_ProactiveDetail),
                rows.Switch("pref.pr.openInApp", Texts.Diffs_InApp, Texts.Diffs_InAppDetail),
            });
    }
}
