using System.Collections.Concurrent;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace CrackCrew.Core;

/// <summary>
/// JSON settings shared by the SQLite-backed stores. They mirror Swift's JSONEncoder/JSONDecoder:
/// property names as written (camelCase), nil optionals omitted, and — through the resilient
/// decoders — missing or unknown enum values fall back to defaults instead of failing.
/// </summary>
public static class CrewJson
{
    public static readonly JsonSerializerOptions Options = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNameCaseInsensitive = false,
        WriteIndented = false,
        Converters =
        {
            new RawEnumConverterFactory(),
            new ValueMapConverterFactory()
        }
    };

    public static string Encode<T>(T value) => JsonSerializer.Serialize(value, Options);

    public static byte[] EncodeToBytes<T>(T value) => JsonSerializer.SerializeToUtf8Bytes(value, Options);

    /// Tolerant decode: a payload that Swift would decode with `decodeIfPresent` defaults decodes here too.
    public static T? Decode<T>(string json) where T : class => JsonSerializer.Deserialize<T>(json, Options);

    public static T? Decode<T>(ReadOnlySpan<byte> json) where T : class => JsonSerializer.Deserialize<T>(json, Options);

    public static T? Decode<T>(Stream json) where T : class => JsonSerializer.Deserialize<T>(json, Options);
}

/// <summary>
/// Reads and writes enums by their Swift raw value (`agy_cli`, `watchdogRestart`, …) and maps values
/// it does not recognise to the enum's first member — the `decodeIfPresent` fallback in the Swift decoders.
/// </summary>
public sealed class RawEnumConverter<T>() : JsonConverter<T> where T : struct, Enum
{
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.String) return default;
        var text = reader.GetString();
        if (text is null) return default;
        foreach (var name in RawEnumConverterFactory.Names<T>())
        {
            if (string.Equals(name.Raw, text, StringComparison.Ordinal)) return (T)(object)name.Value;
        }
        return default;
    }

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
    {
        var raw = RawEnumConverterFactory.Names<T>().Length > 0
            ? RawEnumConverterFactory.RawValue(value)
            : value.ToString();
        writer.WriteStringValue(raw);
    }
}

public sealed class RawEnumConverterFactory : JsonConverterFactory
{
    internal sealed record EnumName(string Raw, Enum Value);

    private static readonly ConcurrentDictionary<Type, EnumName[]> Cache = new();

    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsEnum && !typeToConvert.IsDefined(typeof(JsonConverterAttribute), false);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
    {
        var converterType = typeof(RawEnumConverter<>).MakeGenericType(typeToConvert);
        return (JsonConverter?)Activator.CreateInstance(converterType);
    }

    /// Raw names come from `RawValue()` extension methods generated for every persisted enum.
    internal static EnumName[] Names<TEnum>() where TEnum : struct, Enum => Cache.GetOrAdd(typeof(TEnum), static type =>
    {
        var values = Enum.GetValues(type).Cast<Enum>().ToArray();
        var method = RawEnumMethods.RawValueMethod(type);
        return values.Select(value =>
        {
            var raw = method?.Invoke(null, new object[] { value }) as string;
            return new EnumName(raw ?? value.ToString(), value);
        }).ToArray();
    });

    internal static string RawValue<TEnum>(TEnum value) where TEnum : struct, Enum
        => Names<TEnum>().First(name => EqualityComparer<TEnum>.Default.Equals((TEnum)(object)name.Value, value)).Raw;
}

/// <summary>
/// Locates the `RawValue(this T)` extension method of an enum type. The method lives on a static
/// extensions class, and `Type.GetMethods` on an enum returns none of them — so the extensions
/// classes of the assembly are scanned once.
/// </summary>
internal static class RawEnumMethods
{
    private static readonly Dictionary<Type, MethodInfo> Methods = Build();

    private static Dictionary<Type, MethodInfo> Build()
    {
        var map = new Dictionary<Type, MethodInfo>();
        foreach (var type in typeof(RawEnumMethods).Assembly.GetTypes())
        {
            if (!type.IsClass || !type.IsAbstract || !type.IsSealed) continue;
            foreach (var method in type.GetMethods(BindingFlags.Public | BindingFlags.Static))
            {
                if (method.Name != "RawValue" || !method.IsDefined(typeof(System.Runtime.CompilerServices.ExtensionAttribute), false)) continue;
                var parameter = method.GetParameters()[0];
                if (parameter.ParameterType.IsEnum) map.TryAdd(parameter.ParameterType, method);
            }
        }
        return map;
    }

    public static MethodInfo? RawValueMethod(Type enumType) => Methods.GetValueOrDefault(enumType);
}

/// ValueMap needs a parameterless constructor *and* structural copies out of JSON.
public sealed class ValueMapConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert)
        => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(ValueMap<,>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
    {
        var keyType = typeToConvert.GetGenericArguments()[0];
        var valueType = typeToConvert.GetGenericArguments()[1];
        var converterType = typeof(ValueMapConverter<,>).MakeGenericType(keyType, valueType);
        return (JsonConverter?)Activator.CreateInstance(converterType, options);
    }

    private sealed class ValueMapConverter<TKey, TValue>(JsonSerializerOptions options) : JsonConverter<ValueMap<TKey, TValue>>
        where TKey : notnull
    {
        public override ValueMap<TKey, TValue> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            var map = new ValueMap<TKey, TValue>();
            if (reader.TokenType != JsonTokenType.StartObject) return map;
            while (reader.Read())
            {
                if (reader.TokenType == JsonTokenType.EndObject) return map;
                // A property name is already unescaped text, not JSON to parse.
                var keyText = reader.GetString()!;
                reader.Read();
                TKey key;
                if (typeof(TKey) == typeof(string)) key = (TKey)(object)keyText;
                else if (typeof(TKey) == typeof(Guid)) key = (TKey)(object)Guid.Parse(keyText);
                else key = JsonSerializer.Deserialize<TKey>("\"" + JsonSerializer.Serialize(keyText)[1..^1] + "\"", options)
                    ?? throw new JsonException($"Invalid dictionary key '{keyText}'.");
                var value = JsonSerializer.Deserialize<TValue>(ref reader, options)!;
                map[key] = value;
            }
            return map;
        }

        public override void Write(Utf8JsonWriter writer, ValueMap<TKey, TValue> value, JsonSerializerOptions options)
        {
            writer.WriteStartObject();
            foreach (var pair in value)
            {
                var name = pair.Key switch
                {
                    string text => text,
                    Guid guid => guid.ToString("D"),
                    _ => JsonSerializer.Serialize(pair.Key, options).Trim('"')
                };
                writer.WritePropertyName(name);
                JsonSerializer.Serialize(writer, pair.Value, options);
            }
            writer.WriteEndObject();
        }
    }
}
