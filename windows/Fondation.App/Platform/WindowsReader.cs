using Fondation.App.Conversation;
using Fondation.App.Settings;
using Microsoft.UI.Dispatching;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Media.SpeechSynthesis;

namespace Fondation.App.Platform;

/// <summary>Reads a text aloud with a voice of Windows. The voice area may put the voices of the daemon in its place.</summary>
internal sealed class WindowsReader(Prefs prefs, DispatcherQueue queue, Action<string> log) : IReader
{
    private const string SpeedKey = "pref.readAloud.speed", VoiceKey = "pref.readAloud.voice", SkipKey = "pref.readAloud.skipCode";
    private MediaPlayer? player;
    private int turn;

    public string? Current { get; private set; }
    public bool Paused { get; private set; }
    public bool Preparing { get; private set; }
    public event Action? Changed;

    public double Speed
    {
        get => Math.Clamp(prefs.Number(SpeedKey, 1), 0.5, 2);
        set
        {
            prefs.Set(SpeedKey, value);
            if (player is not null) player.PlaybackSession.PlaybackRate = value;
            Changed?.Invoke();
        }
    }

    public bool Read(string text)
    {
        Stop();
        if (Rust.ReadAloudText(text, prefs.Bool(SkipKey)) is not { } words) return false;
        (Current, Preparing) = (text, true);
        Changed?.Invoke();
        _ = PlayAsync(words, ++turn);
        return true;
    }

    private async Task PlayAsync(string words, int mine)
    {
        try
        {
            using var voice = new SpeechSynthesizer();
            var wanted = prefs.Text(VoiceKey);
            if (SpeechSynthesizer.AllVoices.FirstOrDefault(v => v.Id == wanted) is { } chosen) voice.Voice = chosen;
            var stream = await voice.SynthesizeTextToStreamAsync(words);
            if (mine != turn) { stream.Dispose(); return; }
            player = new MediaPlayer { Source = MediaSource.CreateFromStream(stream, stream.ContentType) };
            player.PlaybackSession.PlaybackRate = Speed;
            player.MediaEnded += (_, _) => queue.TryEnqueue(() => { if (mine == turn) Stop(); });
            player.MediaFailed += (_, e) => queue.TryEnqueue(() => { log($"read aloud: {e.Error}"); if (mine == turn) Stop(); });
            player.Play();
            Preparing = false;
            Changed?.Invoke();
        }
        // A Windows without any voice, or without sound.
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            log($"read aloud: {e.GetType().Name} {e.HResult:X8}");
            if (mine == turn) Stop();
        }
    }

    public void Pause()
    {
        player?.Pause();
        Paused = true;
        Changed?.Invoke();
    }

    public void Resume()
    {
        player?.Play();
        Paused = false;
        Changed?.Invoke();
    }

    public void Stop()
    {
        turn++;
        player?.Dispose();
        player = null;
        if (Current is null) return;
        (Current, Paused, Preparing) = (null, false, false);
        Changed?.Invoke();
    }
}
