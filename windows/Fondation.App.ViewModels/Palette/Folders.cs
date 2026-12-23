namespace Fondation.App.Palette;

/// <summary>The folders of a typed path, for the palette and the folder field of a new project.</summary>
public static class Folders
{
    public const int Most = 30;

    /// <summary>A query that is a path: <c>~</c>, <c>/x</c>, <c>\\server</c>, <c>C:\x</c>.</summary>
    public static bool IsPath(string query) =>
        query.StartsWith('~') || query.StartsWith('/') || query.StartsWith('\\')
        || (query.Length >= 2 && char.IsAsciiLetter(query[0]) && query[1] == ':');

    /// <summary>
    /// The folders inside the path when it ends with a separator (or is <c>~</c>), else those beside it that
    /// start with its last part. Hidden ones are left out. Reads the disk: call it off the UI thread.
    /// </summary>
    public static IReadOnlyList<(string Name, string Path)> List(string query)
    {
        try
        {
            var path = query.Replace('/', '\\');
            if (path.StartsWith('~')) path = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + (path.Length == 1 ? "\\" : path[1..]);
            if (path.Length == 2 && path[1] == ':') path += '\\';
            var inside = path.EndsWith('\\');
            var parent = inside ? path : Path.GetDirectoryName(path);
            var start = inside ? "" : Path.GetFileName(path);
            if (string.IsNullOrEmpty(parent) || !Directory.Exists(parent)) return [];
            return [.. new DirectoryInfo(parent).EnumerateDirectories()
                .Where(d => !d.Name.StartsWith('.') && (d.Attributes & (FileAttributes.Hidden | FileAttributes.System)) == 0
                    && d.Name.StartsWith(start, StringComparison.CurrentCultureIgnoreCase))
                .OrderBy(d => d.Name, StringComparer.CurrentCultureIgnoreCase).Take(Most).Select(d => (d.Name, d.FullName))];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or System.Security.SecurityException) { return []; }
    }
}
