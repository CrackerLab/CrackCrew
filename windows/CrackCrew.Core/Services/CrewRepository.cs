using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Runtime.InteropServices;

namespace CrackCrew.Core;

/// <summary>
/// Owns the crew SQLite database: the persisted app state, the per-room message rows and the usage
/// ledger, plus the per-agent API credentials. CrewPersistenceActor serializes every call.
/// </summary>
public sealed class CrewRepository
{
    private readonly LocalSQLite _database;
    private readonly bool _readOnly;
    private readonly string _stateJSON;
    private readonly string _usageJSON;
    private readonly string _credentialNamespace;
    private byte[]? _lastHeader;
    private byte[]? _lastStateRevision;
    private List<TaskRoom> _lastRooms = [];
    private List<UsageLedgerEntry> _lastUsage = [];
    private List<UsageLedgerEntry> _legacyUsage = [];
    private Dictionary<string, string> _keys = new(StringComparer.Ordinal);
    private HashSet<string> _legacyCredentials = new(StringComparer.Ordinal);
    private bool _stateLoaded;
    private bool _usageLoaded;
    public string? StateRecoveryMessage { get; private set; }

    public CrewRepository(string root, bool readOnly = false)
    {
        _readOnly = readOnly;
        _stateJSON = Paths.Append(root, "state.json");
        _usageJSON = Paths.Append(root, "usage.json");
        // WIN: Swift hashes `root.standardizedFileURL.path`; the lexical full path is the same
        // normalization on Windows (no symlink resolution, trailing separators removed).
        _credentialNamespace = Hashing.Sha256Hex(Path.GetFullPath(root))[..12];

        _database = new LocalSQLite(Paths.Append(root, "crew.sqlite3"), readOnly);
        if (readOnly) return;
        EnableWAL(_database);
        _database.Run("PRAGMA synchronous = FULL");
        _database.Run("PRAGMA foreign_keys = ON");
        _database.Transaction(() =>
        {
            _database.Run("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, payload BLOB NOT NULL)");
            _database.Run("CREATE TABLE IF NOT EXISTS rooms (id TEXT PRIMARY KEY, position INTEGER NOT NULL, payload BLOB NOT NULL)");
            _database.Run("""
                CREATE TABLE IF NOT EXISTS messages (room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
                  position INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY (room_id, position)) WITHOUT ROWID
                """);
            _database.Run("CREATE TABLE IF NOT EXISTS usage (id TEXT PRIMARY KEY, payload BLOB NOT NULL)");
        });
    }

    private static void EnableWAL(LocalSQLite database)
    {
        // SQLite may return BUSY immediately when the first journal-mode change races
        // a reader. Keep the profile writable if that short-lived reader releases it.
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(2);
        while (true)
        {
            try
            {
                database.Run("PRAGMA journal_mode = WAL");
                return;
            }
            catch (LocalSQLiteException)
            {
                var code = sqlite3_errcode(database.Handle);
                if ((code is not (SqliteBusy or SqliteLocked)) || DateTime.UtcNow >= deadline) throw;
                Thread.Sleep(50);
            }
        }
    }

    public PersistedAppState? LoadState()
    {
        _stateLoaded = false;
        StateRecoveryMessage = null;
        var state = _database.Transaction(() =>
        {
            _lastStateRevision = Metadata("state-revision");
            return ReadState();
        }, immediate: false);
        _stateLoaded = StateRecoveryMessage is null;
        return state;
    }

    private PersistedAppState? ReadState()
    {
        var header = Metadata("state");
        if (header is not null)
        {
            var state = Decode<PersistedAppState>(header);
            var messages = new Dictionary<string, List<ChatMessage>>(StringComparer.Ordinal);
            var unreadableRows = 0;
            _database.Rows("SELECT room_id, payload FROM messages ORDER BY room_id, position", row =>
            {
                var id = LocalSQLite.OptionalText(row, 0);
                if (id is null) return;
                try
                {
                    if (!messages.TryGetValue(id, out var list))
                    {
                        list = [];
                        messages[id] = list;
                    }
                    list.Add(Decode<ChatMessage>(LocalSQLite.Blob(row, 1)));
                }
                catch (Exception)
                {
                    unreadableRows++;
                }
            });
            _database.Rows("SELECT id, payload FROM rooms ORDER BY position", row =>
            {
                try
                {
                    var rawID = LocalSQLite.OptionalText(row, 0);
                    if (rawID is null || !Guid.TryParse(rawID, out var id))
                    {
                        unreadableRows++;
                        return;
                    }
                    var room = Decode<TaskRoom>(LocalSQLite.Blob(row, 1));
                    room.Id = id;
                    room.Messages = new ValueList<ChatMessage>(messages.TryGetValue(rawID, out var list) ? list : []);
                    state.Rooms.Add(room);
                }
                catch (Exception)
                {
                    unreadableRows++;
                }
            });
            if (unreadableRows > 0)
            {
                StateRecoveryMessage = "有 " + unreadableRows + " 条本地任务或消息记录无法读取，已保留原始数据。";
            }
            PersistedAppState? legacy = null;
            try { legacy = ReadLegacy<PersistedAppState>(_stateJSON); } catch { }
            var legacyKeys = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var agent in legacy?.Agents ?? [])
            {
                legacyKeys.TryAdd(agent.Id, agent.ApiKey);
            }
            for (var index = 0; index < state.Agents.Count; index++)
            {
                if (state.Agents[index].Driver != DriverType.OpenAIAPI) continue;
                var id = state.Agents[index].Id;
                string? saved = null;
                try { saved = ReadKey(id); } catch { saved = null; }
                state.Agents[index].ApiKey = saved ?? "";
                if (saved is not null) _keys[id] = saved;
                // A legacy key remains accessible while migrating a profile made by the earlier app.
                if (saved is null && legacyKeys.TryGetValue(id, out var legacyKey) && legacyKey.Length > 0
                    && Metadata("credential-deleted-" + id) is null)
                {
                    state.Agents[index].ApiKey = legacyKey;
                    _legacyCredentials.Add(id);
                }
            }
            _lastHeader = header;
            _lastRooms = CloneRooms(state.Rooms);
            return state;
        }

        var imported = ReadLegacy<PersistedAppState>(_stateJSON);
        _legacyCredentials = new HashSet<string>(
            (imported?.Agents ?? []).Where(agent => agent.ApiKey.Length > 0).Select(agent => agent.Id),
            StringComparer.Ordinal);
        return imported;
    }

    public void SaveState(PersistedAppState state)
    {
        if (_readOnly || !_stateLoaded)
        {
            throw new LocalSQLiteException("历史数据尚未读取或只读，保存已暂停。");
        }
        var header = state with
        {
            Rooms = [],
            Agents = new ValueList<AgentConfig>(state.Agents.Select(agent =>
                agent.Driver == DriverType.OpenAIAPI ? agent with { ApiKey = "" } : agent with { }))
        };
        var headerBytes = Encode(header);
        var previous = new Dictionary<Guid, (int Position, TaskRoom Room)>();
        for (var index = 0; index < _lastRooms.Count; index++)
        {
            previous.TryAdd(_lastRooms[index].Id, (index, _lastRooms[index]));
        }
        var kept = state.Rooms.Select(room => room.Id).ToHashSet();
        var deleted = previous.Keys.Where(id => !kept.Contains(id)).ToList();
        var nextKeys = new Dictionary<string, string>(_keys, StringComparer.Ordinal);
        var clearedKeys = new List<string>();

        var revision = _database.Transaction(() =>
        {
            if (!BytesEqual(Metadata("state-revision"), _lastStateRevision))
            {
                throw new LocalSQLiteException("任务记录已由其他实例更新。本次未覆盖。请退出其他实例后重新打开。");
            }
            var headerUnchanged = BytesEqual(_lastHeader, headerBytes);
            var changed = !headerUnchanged || deleted.Count > 0;
            if (!headerUnchanged) SetMetadata("state", headerBytes);
            _database.Changes("DELETE FROM rooms WHERE id = ?",
                deleted.Select(id => new[] { SqlValue.Text(UUIDText(id)) }).ToList());
            for (var position = 0; position < state.Rooms.Count; position++)
            {
                var room = state.Rooms[position];
                var former = previous.TryGetValue(room.Id, out var value) ? value : ((int Position, TaskRoom Room)?)null;
                var summary = room with { Messages = [] };
                TaskRoom? previousSummary = null;
                var formerPosition = 0;
                if (former is { } existing)
                {
                    previousSummary = existing.Room with { Messages = [] };
                    formerPosition = existing.Position;
                }
                if (former is null || position != formerPosition || !summary.Equals(previousSummary))
                {
                    _database.Run("""
                        INSERT INTO rooms (id, position, payload) VALUES (?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET position = excluded.position, payload = excluded.payload
                        """, SqlValue.Text(UUIDText(room.Id)), SqlValue.Integer(position), SqlValue.Blob(Encode(summary)));
                    changed = true;
                }
                if (SaveMessages(room.Messages, former?.Room.Messages ?? [], UUIDText(room.Id)))
                {
                    changed = true;
                }
            }
            // Change secrets after validating the revision and executing all room/message writes.
            foreach (var agent in state.Agents)
            {
                if (agent.Driver != DriverType.OpenAIAPI) continue;
                if (agent.ApiKey.Length > 0 && (!_keys.TryGetValue(agent.Id, out var saved) || saved != agent.ApiKey))
                {
                    WriteKey(agent.ApiKey, agent.Id);
                    nextKeys[agent.Id] = agent.ApiKey;
                    changed = true;
                }
                else if (agent.ApiKey.Length == 0 && (_keys.ContainsKey(agent.Id) || _legacyCredentials.Contains(agent.Id)))
                {
                    RemoveKey(agent.Id);
                    nextKeys.Remove(agent.Id);
                    clearedKeys.Add(agent.Id);
                    SetMetadata("credential-deleted-" + agent.Id, [1]);
                    changed = true;
                }
            }
            if (changed)
            {
                var revisionBytes = Encoding.UTF8.GetBytes(Guid.NewGuid().ToString("D").ToUpperInvariant());
                SetMetadata("state-revision", revisionBytes);
                return revisionBytes;
            }
            return _lastStateRevision;
        });
        _keys = nextKeys;
        _lastStateRevision = revision;
        _lastHeader = headerBytes;
        _lastRooms = CloneRooms(state.Rooms);
        _legacyCredentials.ExceptWith(clearedKeys);
    }

    public List<UsageLedgerEntry> LoadUsage()
    {
        var result = new List<UsageLedgerEntry>();
        if (Metadata("usage") is null)
        {
            result = ReadLegacy<List<UsageLedgerEntry>>(_usageJSON) ?? [];
            _legacyUsage = new List<UsageLedgerEntry>(result);
        }
        else
        {
            _database.Rows("SELECT payload FROM usage ORDER BY rowid", row =>
                result.Add(Decode<UsageLedgerEntry>(LocalSQLite.Blob(row, 0))));
            _lastUsage = new List<UsageLedgerEntry>(result);
        }
        _usageLoaded = true;
        return result;
    }

    public void SaveUsage(IReadOnlyList<UsageLedgerEntry> usage)
    {
        if (_readOnly || !_usageLoaded)
        {
            throw new LocalSQLiteException("原用量数据尚未读取或只读，保存已暂停。");
        }
        var old = new Dictionary<Guid, UsageLedgerEntry>();
        foreach (var entry in _lastUsage) old.TryAdd(entry.Id, entry);
        var present = usage.Select(entry => entry.Id).ToHashSet();
        var changes = usage.Where(entry => !old.TryGetValue(entry.Id, out var previous) || !previous.Equals(entry)).ToList();
        _database.Transaction(() =>
        {
            if (Metadata("usage") is null) SetMetadata("usage", [1]);
            _database.Changes("DELETE FROM usage WHERE id = ?",
                old.Keys.Where(id => !present.Contains(id)).Select(id => new[] { SqlValue.Text(UUIDText(id)) }).ToList());
            _database.Changes("""
                INSERT INTO usage(id, payload) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
                """, changes.Select(entry => new[] { SqlValue.Text(UUIDText(entry.Id)), SqlValue.Blob(Encode(entry)) }).ToList());
        });
        _lastUsage = new List<UsageLedgerEntry>(usage);
        _legacyUsage.Clear();
    }

    public void AppendUsage(UsageLedgerEntry entry)
    {
        if (_readOnly || !_usageLoaded)
        {
            throw new LocalSQLiteException("原用量数据尚未读取或只读，保存已暂停。");
        }
        if (Metadata("usage") is null)
        {
            SaveUsage(_legacyUsage.Append(entry).ToList());
            return;
        }
        _database.Run("INSERT OR IGNORE INTO usage(id, payload) VALUES (?, ?)",
            SqlValue.Text(UUIDText(entry.Id)), SqlValue.Blob(Encode(entry)));
        if (sqlite3_changes(_database.Handle) > 0) _lastUsage.Add(entry);
    }

    private bool SaveMessages(IReadOnlyList<ChatMessage> messages, IReadOnlyList<ChatMessage> previous, string roomId)
    {
        // WIN: Swift short-circuits when both arrays share copy-on-write storage (same base address);
        // reference equality on the C# lists covers the same case (shared storage means equal contents).
        if (ReferenceEquals(messages, previous)) return false;
        var commonCount = Math.Min(messages.Count, previous.Count);
        var different = new List<int>();
        for (var index = 0; index < messages.Count; index++)
        {
            if (index >= commonCount || !messages[index].Equals(previous[index])) different.Add(index);
        }
        if (messages.Count < previous.Count)
        {
            _database.Run("DELETE FROM messages WHERE room_id = ? AND position >= ?",
                SqlValue.Text(roomId), SqlValue.Integer(messages.Count));
        }
        _database.Changes("""
            INSERT INTO messages (room_id, position, payload) VALUES (?, ?, ?)
            ON CONFLICT(room_id, position) DO UPDATE SET payload = excluded.payload
            """, different.Select(index => new[]
            {
                SqlValue.Text(roomId), SqlValue.Integer(index), SqlValue.Blob(Encode(messages[index]))
            }).ToList());
        return different.Count > 0 || messages.Count < previous.Count;
    }

    private byte[]? Metadata(string key)
    {
        byte[]? result = null;
        _database.Rows("SELECT payload FROM metadata WHERE key = ?", row => result = LocalSQLite.Blob(row, 0), SqlValue.Text(key));
        return result;
    }

    private void SetMetadata(string key, byte[] data)
    {
        _database.Run("INSERT OR REPLACE INTO metadata (key, payload) VALUES (?, ?)", SqlValue.Text(key), SqlValue.Blob(data));
    }

    private T? ReadLegacy<T>(string file) where T : class
    {
        if (!File.Exists(file)) return null;
        // The legacy JSON was written by the earlier app with ISO 8601 dates.
        return JsonSerializer.Deserialize<T>(File.ReadAllBytes(file), LegacyOptions);
    }

    private string? ReadKey(string id) => SecretStore.TryGet(CredentialServicePrefix + _credentialNamespace, id) is { } data
        ? Encoding.UTF8.GetString(data)
        : null;

    private void WriteKey(string key, string id)
    {
        try
        {
            SecretStore.Set(CredentialServicePrefix + _credentialNamespace, id, Encoding.UTF8.GetBytes(key));
        }
        catch (Exception error)
        {
            // WIN: SecretStore has no OSStatus codes; the failure text stands in for `credentialError(status)`.
            throw new LocalSQLiteException("无法访问成员的钥匙串凭证（" + error.Message + "）。");
        }
    }

    private void RemoveKey(string id)
    {
        try
        {
            SecretStore.Delete(CredentialServicePrefix + _credentialNamespace, id);
        }
        catch (Exception error)
        {
            throw new LocalSQLiteException("无法访问成员的钥匙串凭证（" + error.Message + "）。");
        }
    }

    // MARK: - Payload codec (JSONEncoder/JSONDecoder shape)

    private const string CredentialServicePrefix = "com.cracker.crackcrew.providers.";

    /// `uuidString` — Swift persists UUIDs uppercase with dashes.
    internal static string UUIDText(Guid id) => id.ToString("D").ToUpperInvariant();

    /// <summary>
    /// The Swift encoder writes camelCase keys and milliseconds-since-1970 dates, and the synthesized
    /// enum decoders throw on unknown raw values. Every payload also decodes through the resilient
    /// `init(from decoder:)` extensions of Models.swift, which apply defaults for ABSENT fields
    /// (<c>decodeIfPresent ?? fallback</c>) — <see cref="ResilientModelConverterFactory"/> carries
    /// those defaults, so both decode paths here match Swift exactly.
    /// </summary>
    internal static readonly JsonSerializerOptions PayloadOptions = BuildOptions(millisecondsSince1970: true, resilientDefaults: true);
    private static readonly JsonSerializerOptions LegacyOptions = BuildOptions(millisecondsSince1970: false, resilientDefaults: true);

    private static JsonSerializerOptions BuildOptions(bool millisecondsSince1970, bool resilientDefaults = false)
    {
        var options = new JsonSerializerOptions
        {
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            PropertyNamingPolicy = SwiftCamelCaseNamingPolicy.Instance,
        };
        if (millisecondsSince1970) options.Converters.Add(new MillisecondsSince1970Converter());
        options.Converters.Add(new StrictEnumConverterFactory());
        options.Converters.Add(new PayloadValueMapConverterFactory());
        if (resilientDefaults) options.Converters.Add(new ResilientModelConverterFactory());
        return options;
    }

    private static byte[] Encode<T>(T value) => JsonSerializer.SerializeToUtf8Bytes(value, PayloadOptions);

    private static T Decode<T>(byte[] data) where T : class
        => JsonSerializer.Deserialize<T>(data, PayloadOptions)
            ?? throw new JsonException("The payload decoded to null.");

    private static bool BytesEqual(byte[]? left, byte[]? right)
    {
        if (left is null || right is null) return left is null && right is null;
        return left.AsSpan().SequenceEqual(right);
    }

    // Swift copies model structs at every call boundary; the caller may keep mutating its lists, so
    // the repository snapshots the room/message graphs it retains for change detection.
    private static List<TaskRoom> CloneRooms(IEnumerable<TaskRoom> rooms) => rooms.Select(CloneRoom).ToList();

    internal static TaskRoom CloneRoom(TaskRoom room) => room with
    {
        Messages = new ValueList<ChatMessage>(room.Messages.Select(CloneMessage)),
        AgentSessions = new ValueMap<string, string>(room.AgentSessions),
        MemberIds = room.MemberIds is null ? null : new ValueList<string>(room.MemberIds),
        Todos = room.Todos is null ? null : new ValueList<TaskTodoItem>(room.Todos),
        CheckpointTurns = room.CheckpointTurns is null ? null : new ValueMap<Guid, CheckpointChatTurn>(
            room.CheckpointTurns.Select(pair => KeyValuePair.Create(pair.Key, pair.Value with
            {
                TodosBefore = pair.Value.TodosBefore is null ? null : new ValueList<TaskTodoItem>(pair.Value.TodosBefore),
                TodosAfter = pair.Value.TodosAfter is null ? null : new ValueList<TaskTodoItem>(pair.Value.TodosAfter),
            }))),
    };

    private static ChatMessage CloneMessage(ChatMessage message) => message with
    {
        Activities = new ValueList<ToolActivity>(message.Activities),
        FileCards = new ValueList<FileCardItem>(message.FileCards),
        WorkspaceChanges = message.WorkspaceChanges is null ? null : new ValueList<ReviewFileChange>(message.WorkspaceChanges),
    };

    // MARK: - winsqlite3 counters (LocalSQLite exposes the handle but not these entry points)

    private const int SqliteBusy = 5;
    private const int SqliteLocked = 6;

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_errcode(IntPtr database);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_changes(IntPtr database);
}

/// <summary>Lowercases the leading letter only — the C# ported property names differ from the Swift
/// CodingKeys exactly there (e.g. <c>ApiBaseURL</c> ↔ <c>apiBaseURL</c>, <c>ReplyID</c> ↔ <c>replyID</c>).</summary>
public sealed class SwiftCamelCaseNamingPolicy : JsonNamingPolicy
{
    public static readonly SwiftCamelCaseNamingPolicy Instance = new();

    public override string ConvertName(string name)
    {
        if (name.Length == 0 || !char.IsUpper(name[0])) return name;
        return char.ToLowerInvariant(name[0]) + name[1..];
    }
}

/// <summary>
/// Strict counterpart of the resilient enum decoding: an unknown raw value throws, exactly like the
/// Swift synthesized RawRepresentable decoding (absent fields still fall back to defaults).
/// </summary>
public sealed class StrictEnumConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert)
        => typeToConvert.IsEnum && !typeToConvert.IsDefined(typeof(JsonConverterAttribute), false);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(StrictEnumConverter<>).MakeGenericType(typeToConvert));
}

public sealed class StrictEnumConverter<T> : JsonConverter<T> where T : struct, Enum
{
    // Same raw-name resolution as CrewJson's RawEnumConverter, strict on unknown values.
    private static readonly (string Raw, T Value)[] Names = BuildNames();

    private static (string Raw, T Value)[] BuildNames()
    {
        var method = RawEnumMethods.RawValueMethod(typeof(T));
        return Enum.GetValues<T>().Select(value =>
        {
            var raw = method?.Invoke(null, new object[] { value }) as string;
            return (raw ?? value.ToString(), value);
        }).ToArray();
    }

    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.String)
        {
            throw new JsonException("Expected a string raw value for " + typeof(T).Name + ".");
        }
        var text = reader.GetString();
        foreach (var (raw, value) in Names)
        {
            if (string.Equals(raw, text, StringComparison.Ordinal)) return value;
        }
        throw new JsonException("Unknown " + typeof(T).Name + " raw value \"" + text + "\".");
    }

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
    {
        writer.WriteStringValue(Names.First(name => EqualityComparer<T>.Default.Equals(name.Value, value)).Raw);
    }
}

/// <summary>`JSONEncoder.dateEncodingStrategy = .millisecondsSince1970`.</summary>
public sealed class MillisecondsSince1970Converter : JsonConverter<DateTimeOffset>
{
    public override DateTimeOffset Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.Number)
        {
            throw new JsonException("Expected milliseconds since 1970 for a persisted date.");
        }
        return DateTimeOffset.UnixEpoch.AddMilliseconds(reader.GetDouble());
    }

    public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options)
    {
        writer.WriteNumberValue((value - DateTimeOffset.UnixEpoch).TotalMilliseconds);
    }
}

/// <summary>
/// The value-map codec the storage payloads need. WIN: the shared ValueMapConverterFactory.Read
/// parses the raw property-name text as JSON, which throws on every non-empty map (a bare string is
/// not a JSON value); this converter reads string keys verbatim, Guid keys as Swift's uppercase
/// uuidString, and writes the same shapes back.
/// </summary>
public sealed class PayloadValueMapConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert)
        => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(ValueMap<,>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
    {
        var keyType = typeToConvert.GetGenericArguments()[0];
        var valueType = typeToConvert.GetGenericArguments()[1];
        return (JsonConverter?)Activator.CreateInstance(
            typeof(PayloadValueMapConverter<,>).MakeGenericType(keyType, valueType), options);
    }

    private sealed class PayloadValueMapConverter<TKey, TValue>(JsonSerializerOptions options) : JsonConverter<ValueMap<TKey, TValue>>
        where TKey : notnull
    {
        public override ValueMap<TKey, TValue> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            var map = new ValueMap<TKey, TValue>();
            if (reader.TokenType != JsonTokenType.StartObject) return map;
            while (reader.Read())
            {
                if (reader.TokenType == JsonTokenType.EndObject) return map;
                var keyText = reader.GetString()!;
                reader.Read();
                var key = DecodeKey(keyText, options)
                    ?? throw new JsonException($"Invalid dictionary key '{keyText}'.");
                var value = JsonSerializer.Deserialize<TValue>(ref reader, options)!;
                map[key] = value;
            }
            return map;
        }

        private static TKey? DecodeKey(string keyText, JsonSerializerOptions options) =>
            typeof(TKey) == typeof(string)
                ? (TKey)(object)keyText
                : typeof(TKey) == typeof(Guid) && Guid.TryParse(keyText, out var guid)
                    ? (TKey)(object)guid
                    : JsonSerializer.Deserialize<TKey>(JsonSerializer.Serialize(keyText, options), options);

        public override void Write(Utf8JsonWriter writer, ValueMap<TKey, TValue> value, JsonSerializerOptions options)
        {
            writer.WriteStartObject();
            foreach (var pair in value)
            {
                var name = typeof(TKey) == typeof(string) && pair.Key is string text
                    ? text
                    : pair.Key is Guid guid
                        ? CrewRepository.UUIDText(guid)
                        : JsonSerializer.Serialize(pair.Key, options).Trim('"');
                writer.WritePropertyName(name);
                JsonSerializer.Serialize(writer, pair.Value, options);
            }
            writer.WriteEndObject();
        }
    }
}

/// <summary>
/// The resilient `init(from decoder:)` extensions of Models.swift, expressed as decode-time
/// patches: a key ABSENT from the payload receives the same fallback the Swift
/// <c>decodeIfPresent ?? fallback</c> line applies (a present field is never rewritten, so
/// <c>"title": ""</c> stays empty). <see cref="ResilientModelDefaults.Patch"/> mutates a copy of
/// the object before it reaches the model's regular deserializer, keeping the review diff
/// line-for-line against Models.swift.
/// </summary>
public sealed class ResilientModelConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert) => ResilientModelDefaults.Handles(typeToConvert);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
    {
        // The patched text deserializes through a copy of the same options minus this factory: its
        // root would match the factory again and patch itself without end. The nested rooms,
        // messages and entries are covered by Patch, which walks the model's own property types.
        // Write hands the value back to its options, so it needs the factory-less copy as well.
        var inner = new JsonSerializerOptions(options);
        inner.Converters.Remove(this);
        return (JsonConverter?)Activator.CreateInstance(
            typeof(ResilientModelConverterFactory.Converter<>).MakeGenericType(typeToConvert),
            inner, inner.Converters.OfType<MillisecondsSince1970Converter>().Any());
    }

    private sealed class Converter<T>(JsonSerializerOptions inner, bool millisecondsDates)
        : JsonConverter<T> where T : class
    {
        public override T? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            // Parse the whole value first so absence can be told apart from a present default.
            using var document = JsonDocument.ParseValue(ref reader);
            var patched = ResilientModelDefaults.Patch(document.RootElement, typeof(T), millisecondsDates);
            return JsonSerializer.Deserialize<T>(patched ?? document.RootElement.GetRawText(), inner);
        }

        public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
            => JsonSerializer.Serialize(writer, value, inner);
    }
}

internal static class ResilientModelDefaults
{
    private static readonly Dictionary<Type, Action<JsonObject, bool>> Patches = new()
    {
        // AgentConfig.init(from decoder:) — `id` is a non-optional `decode`: an absent id throws,
        // exactly like the Swift decoder (the payload becomes unreadable, not defaulted).
        [typeof(AgentConfig)] = (json, _) =>
        {
            var id = RequiredText(json, "id");
            AbsentText(json, "name", () => id!);
            AbsentText(json, "handle", () => id!);
            AbsentText(json, "roleSummary", () => "");
            AbsentText(json, "driver", () => "custom_cli");
            AbsentText(json, "binaryPath", () => "");
            AbsentText(json, "modelId", () => "");
            AbsentText(json, "apiBaseURL", () => "");
            AbsentText(json, "apiKey", () => "");
            AbsentText(json, "customCommandTemplate", () => "");
            AbsentText(json, "accent", () => "cyan");
            Absent(json, "canBeOrchestrator", () => "false");
            Absent(json, "isEnabled", () => "true");
        },

        [typeof(TokenUsageSnapshot)] = (json, _) =>
        {
            Absent(json, "inputTokens", () => "0");
            Absent(json, "outputTokens", () => "0");
            Absent(json, "thinkingTokens", () => "0");
            Absent(json, "cacheReadTokens", () => "0");
            Absent(json, "cacheWriteTokens", () => "0");
            Absent(json, "totalTokens", () => "0");
        },

        [typeof(UsageLedgerEntry)] = (json, millisecondsDates) =>
        {
            Absent(json, "id", GuidText);
            Absent(json, "timestamp", () => DateText(DateTimeOffset.Now, millisecondsDates));
            Absent(json, "roomId", GuidText);
            AbsentText(json, "roomTitle", () => "未命名任务");
            AbsentText(json, "agentId", () => "");
            AbsentText(json, "agentName", () => "");
            AbsentText(json, "driver", () => "custom_cli");
            AbsentText(json, "modelId", () => "");
            Absent(json, "durationSeconds", () => "0");
            Absent(json, "isFreePool", () => "false");
        },

        [typeof(ChatMessage)] = (json, millisecondsDates) =>
        {
            Absent(json, "id", GuidText);
            AbsentText(json, "senderType", () => "system");
            AbsentText(json, "senderName", () => "");
            AbsentText(json, "content", () => "");
            Absent(json, "activities", () => "[]");
            Absent(json, "fileCards", () => "[]");
            Absent(json, "isStreaming", () => "false");
            Absent(json, "isError", () => "false");
            Absent(json, "timestamp", () => DateText(DateTimeOffset.Now, millisecondsDates));
        },

        [typeof(WatchdogConfig)] = (json, _) =>
        {
            Absent(json, "isEnabled", () => "false");
            AbsentText(json, "targetAgentId", () => "");
            AbsentText(json, "supervisorAgentId", () => "");
            Absent(json, "intervalMinutes", () => "60");
            Absent(json, "maxRestarts", () => "3");
            Absent(json, "restartsUsed", () => "0");
            AbsentText(json, "originalGoal", () => "");
        },

        // TaskRoom.init(from decoder:) — `folderName` falls back to the (possibly generated) id and
        // `updatedAt` to the (possibly decoded) createdAt, in the same order as Swift.
        [typeof(TaskRoom)] = (json, millisecondsDates) =>
        {
            if (!json.ContainsKey("id")) json["id"] = CrewRepository.UUIDText(Guid.NewGuid());
            AbsentText(json, "title", () => "新任务");
            AbsentText(json, "folderName", () => RequiredText(json, "id")!);
            Absent(json, "createdAt", () => DateText(DateTimeOffset.Now, millisecondsDates));
            Absent(json, "updatedAt", () => json.TryGetPropertyValue("createdAt", out var created) && created is not null
                ? created.ToJsonString()
                : DateText(DateTimeOffset.Now, millisecondsDates));
            Absent(json, "messages", () => "[]");
            Absent(json, "agentSessions", () => "{}");
            Absent(json, "snapshotCount", () => "0");
        },

        [typeof(PersistedAppState)] = (json, millisecondsDates) =>
        {
            Absent(json, "agents", () => JsonSerializer.Serialize(AgentConfig.DefaultRoster(), CrewRepository.PayloadOptions));
            AbsentText(json, "activeOrchestratorId", () => "neon");
            Absent(json, "maxAutoHops", () => "3");
            Absent(json, "rooms", () => "[]");
        },
    };

    public static bool Handles(Type type) => Patches.ContainsKey(type);

    /// Returns the patched JSON text, or null when the value is not an object to patch.
    public static string? Patch(JsonElement root, Type type, bool millisecondsDates)
    {
        var node = JsonSerializer.Deserialize<JsonObject>(root.GetRawText());
        if (node is null || !PatchNode(node, type, millisecondsDates)) return null;
        return node.ToJsonString();
    }

    /// <summary>
    /// Applies this object's own defaults, then those of the resilient models nested in its
    /// properties — directly (<c>TaskRoom.Watchdog</c>) and through lists and maps (<c>Rooms</c>,
    /// <c>Messages</c>, <c>CheckpointTurns</c>). The patched root is deserialized without the
    /// resilient factory, so the nested objects cannot rely on a converter pass of their own.
    /// </summary>
    private static bool PatchNode(JsonNode? node, Type type, bool millisecondsDates)
    {
        if (node is not JsonObject json || !Patches.TryGetValue(type, out var patch)) return false;
        patch(json, millisecondsDates);
        foreach (var property in type.GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            var name = property.GetCustomAttribute<JsonPropertyNameAttribute>()?.Name
                ?? SwiftCamelCaseNamingPolicy.Instance.ConvertName(property.Name);
            if (!json.TryGetPropertyValue(name, out var value) || value is null) continue;
            var itemType = ItemTypeOf(property.PropertyType);
            if (itemType is null || !Patches.ContainsKey(itemType)) continue;
            if (value is JsonArray items)
            {
                foreach (var item in items) PatchNode(item, itemType, millisecondsDates);
            }
            else if (value is JsonObject container)
            {
                // A nested model, or a map of them (keyed by name or UUID).
                foreach (var child in IsMap(property.PropertyType)
                         ? container.Select(entry => entry.Value)
                         : new JsonNode?[] { container })
                {
                    PatchNode(child, itemType, millisecondsDates);
                }
            }
        }
        return true;
    }

    private static bool IsMap(Type type)
        => type.IsGenericType
            && (type.GetGenericTypeDefinition() == typeof(ValueMap<,>)
                || type.GetGenericTypeDefinition() == typeof(Dictionary<,>));

    /// The model type held by a list or map property (the value type for maps); null for others.
    private static Type? ItemTypeOf(Type type)
    {
        if (!type.IsGenericType) return null;
        var arguments = type.GetGenericArguments();
        if (IsMap(type)) return arguments[1];
        return typeof(System.Collections.IEnumerable).IsAssignableFrom(type) ? arguments[0] : null;
    }

    /// Inserts `produce()` when `key` is absent — one Swift `decodeIfPresent ?? fallback` line each.
    private static void Absent(JsonObject json, string key, Func<string> produce)
    {
        if (!json.ContainsKey(key)) json[key] = JsonNode.Parse(produce());
    }

    /// Same, for a plain-text fallback: the string becomes the JSON string node itself.
    private static void AbsentText(JsonObject json, string key, Func<string> produce)
    {
        if (!json.ContainsKey(key)) json[key] = produce();
    }

    private static string? RequiredText(JsonObject json, string key)
    {
        if (json.TryGetPropertyValue(key, out var node) && node is JsonValue value
            && value.TryGetValue<string>(out var text))
        {
            return text;
        }
        throw new JsonException("The payload misses the required string key \"" + key + "\".");
    }

    private static string GuidText() => "\"" + Guid.NewGuid().ToString("D") + "\"";

    /// Swift's default is a `Date()` instance, independent of the decoder's date strategy.
    private static string DateText(DateTimeOffset date, bool millisecondsDates) => millisecondsDates
        ? ((long)(date - DateTimeOffset.UnixEpoch).TotalMilliseconds)
            .ToString(System.Globalization.CultureInfo.InvariantCulture)
        : "\"" + date.Iso8601() + "\"";
}
