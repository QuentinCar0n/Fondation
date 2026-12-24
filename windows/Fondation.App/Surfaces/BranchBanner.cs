using Fondation.App.Controls;
using Fondation.App.Conversation;
using Microsoft.UI.Xaml;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>"Branch changed from": the folder of the project is on another branch than the one the thread last ran on.</summary>
internal static class BranchBanner
{
    /// <summary>Null when there is nothing to say.</summary>
    public static FrameworkElement? Of(ProjectFacts facts)
    {
        if (facts.BranchChanged is not { } change) return null;
        ShellBanner view = null!;
        async Task RestoreAsync()
        {
            if (facts.Restoring) return;
            if (facts.Git is { Dirty: > 0 } && !await Dialogs.AskAsync(view.XamlRoot, Texts.BranchNotice_Ask.Fill(("branch", change.from)), Texts.BranchNotice_AskDetail, Texts.BranchNotice_Switch)) return;
            await facts.RestoreAsync(change);
        }
        // The core has no verb for it: what is pressed is known here.
        var action = new BannerAction(BannerVerb.RefreshShell, facts.Restoring ? Texts.BranchNotice_Restoring : Texts.BranchNotice_Restore, change.from);
        var banner = new ThreadBanner("branch:" + change.from, BannerTone.Neutral, BannerIcon.Check, Texts.BranchNotice_Title.Fill(("branch", change.from)), "", "", "", [action], Texts.BranchNotice_Dismiss, 0);
        view = new ShellBanner(banner, _ => { var done = RestoreAsync(); }, () => facts.DismissBranch(change), AppIcon.Branch);
        return view.Tip(Texts.BranchNotice_Tip.Fill(("from", change.from), ("to", change.to)));
    }
}
