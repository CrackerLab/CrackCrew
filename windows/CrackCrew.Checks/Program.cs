using System.Reflection;

namespace CrackCrew.Checks;

/// <summary>Marks a check. Checks are public static methods (void or `Task`) on any static class
/// in this assembly; they mirror the `func test…` methods of Tests/GlassCrewTests one for one.</summary>
[AttributeUsage(AttributeTargets.Method)]
public sealed class CheckAttribute(string name) : Attribute
{
    public string Name { get; } = name;
}

/// <summary>Assertion helpers. A failed check throws <see cref="CheckFailure"/> and is reported
/// without stopping the run.</summary>
public static class Check
{
    public sealed class CheckFailure(string message) : Exception(message);

    public static void True(bool condition, string message)
    {
        if (!condition) throw new CheckFailure(message);
    }

    public static void False(bool condition, string message)
    {
        if (condition) throw new CheckFailure(message);
    }

    public static void Equal<T>(T? expected, T? actual, string message)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
        {
            throw new CheckFailure($"{message}\n      expected: {Show(expected)}\n      actual:   {Show(actual)}");
        }
    }

    public static void NotNull<T>(T? value, string message) where T : class
    {
        if (value is null) throw new CheckFailure(message);
    }

    public static void Null<T>(T? value, string message) where T : class
    {
        if (value is not null) throw new CheckFailure($"{message} (got {Show(value)})");
    }

    public static TException Throws<TException>(Action body, string message) where TException : Exception
    {
        try
        {
            body();
        }
        catch (TException error)
        {
            return error;
        }
        catch (Exception error)
        {
            throw new CheckFailure($"{message} — threw {error.GetType().Name} instead of {typeof(TException).Name}: {error.Message}");
        }
        throw new CheckFailure($"{message} — nothing was thrown");
    }

    public static async Task<TException> ThrowsAsync<TException>(Func<Task> body, string message) where TException : Exception
    {
        try
        {
            await body().ConfigureAwait(false);
        }
        catch (TException error)
        {
            return error;
        }
        catch (Exception error)
        {
            throw new CheckFailure($"{message} — threw {error.GetType().Name} instead of {typeof(TException).Name}: {error.Message}");
        }
        throw new CheckFailure($"{message} — nothing was thrown");
    }

    private static string Show<T>(T? value) => value switch
    {
        null => "null",
        string text => "\"" + text + "\"",
        _ => value.ToString() ?? ""
    };
}

static class Program
{
    private static async Task<int> Main(string[] args)
    {
        // Every check gets an isolated profile and no automatic CLI discovery, like the Swift runner.
        var profile = Path.Combine(Path.GetTempPath(), "crackcrew-checks-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(profile);
        Environment.SetEnvironmentVariable("CRACKCREW_DATA_ROOT", profile);
        Environment.SetEnvironmentVariable("CRACKCREW_SKIP_AUTOMATIC_DISCOVERY", "1");

        // Tools print GBK on Chinese Windows; keep the console readable without extra packages.
        Console.OutputEncoding = System.Text.Encoding.UTF8;

        var live = args.Contains("--live");
        var filter = args.FirstOrDefault(argument => !argument.StartsWith('-'));

        // Live checks drive the real OpenCode CLI. Give it a throwaway profile unless the caller
        // pointed XDG_* somewhere on purpose, so test sessions never land in the user's history.
        var isolated = Path.Combine(profile, "opencode-profile");
        if (live && Environment.GetEnvironmentVariable("XDG_DATA_HOME") is null)
        {
            foreach (var part in new[] { "data", "state", "cache", "config" })
            {
                Directory.CreateDirectory(Path.Combine(isolated, part));
                Environment.SetEnvironmentVariable("XDG_" + part.ToUpperInvariant() + "_HOME", Path.Combine(isolated, part));
            }
        }
        var methods = Assembly.GetExecutingAssembly().GetTypes()
            .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.Static))
            .Where(method => method.GetCustomAttribute<CheckAttribute>() is not null
                && (method.ReturnType == typeof(void) || method.ReturnType == typeof(Task)))
            .Select(method => (Method: method, Name: method.GetCustomAttribute<CheckAttribute>()!.Name))
            // Live checks call a real CLI and a real model; they only run on request.
            .Where(entry => live || !entry.Name.StartsWith("Live:", StringComparison.Ordinal))
            .Where(entry => filter is null || entry.Name.Contains(filter, StringComparison.OrdinalIgnoreCase)
                || entry.Method.DeclaringType!.Name.Contains(filter, StringComparison.OrdinalIgnoreCase))
            .OrderBy(entry => entry.Name, StringComparer.Ordinal)
            .ToList();

        var culture = System.Globalization.CultureInfo.CurrentCulture;
        System.Globalization.CultureInfo.CurrentCulture = System.Globalization.CultureInfo.InvariantCulture;

        var failures = new List<string>();
        var passed = 0;
        var clock = System.Diagnostics.Stopwatch.StartNew();
        foreach (var (method, name) in methods)
        {
            try
            {
                if (method.ReturnType == typeof(Task)) await (Task)method.Invoke(null, null)!;
                else method.Invoke(null, null);
                Console.WriteLine("PASS  " + name);
                passed++;
            }
            catch (Exception error)
            {
                var cause = error is TargetInvocationException { InnerException: { } inner } ? inner : error;
                failures.Add(name);
                Console.WriteLine("FAIL  " + name);
                Console.WriteLine("      " + cause.GetType().Name + ": " + cause.Message.Replace("\n", "\n      "));
            }
        }

        System.Globalization.CultureInfo.CurrentCulture = culture;
        try { Directory.Delete(profile, true); } catch { }

        Console.WriteLine();
        Console.WriteLine(passed + " passed, " + failures.Count + " failed, " + methods.Count + " total (" + clock.Elapsed.TotalSeconds.ToString("0.0") + "s)");
        return failures.Count == 0 ? 0 : 1;
    }
}
