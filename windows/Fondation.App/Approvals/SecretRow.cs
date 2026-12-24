using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;

namespace Fondation.App.Approvals;

/// <summary>A value the agent needs and must not see (SecretRequestCard). What is typed goes to the daemon once.</summary>
internal sealed partial class SecretRow : RequestRow
{
    private readonly Dictionary<string, string> values = [];
    private readonly List<Control> fields = [];
    private bool busy;
    private string? outcome;

    public SecretRow(RowContext c) : base(c) => Update(c.Item);

    protected override void Draw(string kind)
    {
        fields.Clear();
        values.Clear();
        if (Rust.SecretCard(kind, outcome) is not { } s) { Content = null; return; }
        var column = Kit.Column(12, Kit.Text(s.label, 14, "Text", FontWeights.Medium, wrap: true),
            s.reason is { } why ? Kit.Text(why, 13, "TextMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true) : null);
        if (s.statusText is { } status)
        {
            column.Children.Add(Kit.Row(6, Kit.Icon(s.status switch { "declined" => AppIcon.Close, "cancelled" => AppIcon.Clock, _ => AppIcon.Lock }, 12), Kit.Text(status, 12, "TextMuted").Id("secretRequestStatus")));
        }
        else if (s.requestId is { } id && !Context.ReadOnly) Open(column, s, id);
        Content = new Grouped(Kit.Box(column, "WarmCard", "SurfaceBorder", 12, new Thickness(16))).Named(s.label, "fd.secret.card");
    }

    private void Open(StackPanel column, SecretCard s, string request)
    {
        if (s.pageUrl is { } url)
        {
            column.Children.Add(SoftButton.Action(s.pageButton ?? url, () => Services.OpenLink(url), icon: AppIcon.Open).With(b => b.HorizontalAlignment = HorizontalAlignment.Left).Id("secretRequestOpenPage"));
        }
        var save = SoftButton.Action(Texts.Secret_Save, prominent: true).With(b => b.HorizontalAlignment = HorizontalAlignment.Left).Id("secretRequestSave");
        var decline = SoftButton.Ghost(Texts.Secret_Decline, text: "TextMuted").Id("fd.secret.decline");

        bool Complete() => !busy && Rust.SecretCardComplete(s.inputs, values);
        void Ready() => (save.IsEnabled, save.Opacity) = Complete() ? (true, 1.0) : (false, 0.5);
        async void Send(string how, Func<Task<bool>> send)
        {
            (busy, outcome) = (true, how);
            // Nothing of it stays on the screen, whatever the daemon says.
            foreach (var f in fields)
            {
                if (f is PasswordBox p) p.Password = ""; else ((TextBox)f).Text = "";
                f.IsEnabled = false;
            }
            values.Clear();
            Ready();
            decline.IsEnabled = false;
            if (await send()) return;
            (busy, outcome) = (false, null);
            foreach (var f in fields) f.IsEnabled = true;
            decline.IsEnabled = true;
            Ready();
        }
        void Save()
        {
            if (!Complete()) return;
            var sent = new Dictionary<string, string>(values);
            Send("saved", () => Requests.SaveSecretAsync(Context.ThreadId, s, sent));
        }

        foreach (var input in s.inputs)
        {
            var field = Field(input, s.hasFields ? input.label : s.label, Ready, Save);
            column.Children.Add(Kit.Column(4, s.hasFields ? Kit.Text(input.label, 12, "TextMuted") : null, field));
        }
        save.Does(Save);
        decline.Does(() => Send("declined", () => Requests.DeclineSecretAsync(Context.ThreadId, request)));
        Ready();
        column.Children.Add(save);
        var note = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Lock, 12, "TextMuted").With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0)), ("*", Kit.Text(s.privacyNote, 12, "TextMuted", wrap: true)));
        column.Children.Add(Kit.Line(8, ("*", note), ("Auto", decline)));
    }

    private FrameworkElement Field(SecretInput input, string name, Action changed, Action send)
    {
        var id = "secretField_" + (input.key.Length == 0 ? "value" : input.key);
        void Enter(object _, KeyRoutedEventArgs e)
        {
            if (e.Key != Windows.System.VirtualKey.Enter) return;
            e.Handled = true;
            send();
        }
        if (!input.secret)
        {
            var box = Fields.Text("", input.placeholder, double.NaN, height: 32, label: name).Id(id);
            box.TextChanged += (_, _) => { values[input.key] = box.Text; changed(); };
            box.KeyDown += Enter;
            fields.Add(box);
            return box;
        }
        var secret = new PasswordBox
        {
            PlaceholderText = input.placeholder, FontFamily = Families.Mono, FontSize = 13, Height = 32, MinHeight = 32, CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 6, 34, 0),
            PasswordRevealMode = PasswordRevealMode.Hidden,
        }.Named(name, id);
        secret.PasswordChanged += (_, _) => { values[input.key] = secret.Password; changed(); };
        secret.KeyDown += Enter;
        fields.Add(secret);
        SoftButton eye = null!;
        eye = SoftButton.OfIcon(AppIcon.Eye, Texts.Secret_Show.Fill(("label", input.label)), () =>
        {
            var show = secret.PasswordRevealMode == PasswordRevealMode.Hidden;
            secret.PasswordRevealMode = show ? PasswordRevealMode.Visible : PasswordRevealMode.Hidden;
            ((RoleIcon)eye.Content).Role = show ? AppIcon.EyeOff : AppIcon.Eye;
            var words = (show ? Texts.Secret_Hide : Texts.Secret_Show).Fill(("label", input.label));
            eye.Tip(words).Named(words);
        }, 22, 13).With(b => b.HorizontalAlignment = HorizontalAlignment.Right).Pad(0, 0, 6, 0);
        return new Grid { Children = { secret, eye } };
    }
}
