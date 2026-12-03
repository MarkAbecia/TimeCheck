using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Npgsql;
using Npgsql.NameTranslation;
using StackExchange.Redis;
using TimeCheck.Application.Abstractions;
using TimeCheck.Domain.Enums;
using TimeCheck.Infrastructure.Caching;
using TimeCheck.Infrastructure.Files;
using TimeCheck.Infrastructure.Notifications;
using TimeCheck.Infrastructure.Persistence;
using TimeCheck.Infrastructure.Security;

namespace TimeCheck.Infrastructure;

public static class DependencyInjection
{
    public static IServiceCollection AddInfrastructure(this IServiceCollection services, IConfiguration config)
    {
        services.AddOptions<EncryptionOptions>().Bind(config.GetSection(EncryptionOptions.Section)).ValidateOnStart();
        services.AddSingleton<FieldEncryptor>();
        services.AddSingleton<IBlindIndexer, BlindIndexer>();
        services.AddSingleton(TimeProvider.System);

        var connectionString = config.GetConnectionString("Default")
            ?? throw new InvalidOperationException("ConnectionStrings:Default is required.");
        services.AddSingleton(_ => BuildDataSource(connectionString));
        services.AddDbContext<AppDbContext>((sp, o) => o
            .UseNpgsql(sp.GetRequiredService<NpgsqlDataSource>(), npgsql =>
            {
                npgsql.MapEnum<UserRole>("user_role", "timecheck", NullTranslator);
                npgsql.MapEnum<MemberStatus>("member_status", "timecheck", NullTranslator);
                npgsql.MapEnum<Gender>("gender", "timecheck", NullTranslator);
                npgsql.MapEnum<EventCategory>("event_category", "timecheck", NullTranslator);
                npgsql.MapEnum<EventCadence>("event_cadence", "timecheck", NullTranslator);
                npgsql.MapEnum<EventScope>("event_scope", "timecheck", NullTranslator);
                npgsql.MapEnum<AttendanceStatus>("attendance_status", "timecheck", NullTranslator);
                npgsql.MapEnum<DevotionSlot>("devotion_slot", "timecheck", NullTranslator);
                npgsql.MapEnum<AiStatus>("ai_status", "timecheck", NullTranslator);
                npgsql.MapEnum<InviteStatus>("invite_status", "timecheck", NullTranslator);
                npgsql.MapEnum<ReportJobStatus>("report_job_status", "timecheck", NullTranslator);
            })
            .UseSnakeCaseNamingConvention());
        services.AddScoped<IAppDbContext>(sp => sp.GetRequiredService<AppDbContext>());

        services.AddSingleton<IConnectionMultiplexer>(_ => ConnectionMultiplexer.Connect(RedisConfiguration(config)));
        services.AddScoped<IUserDirectory, UserDirectory>();
        services.AddSingleton<RedisRateLimiter>();
        services.AddSingleton<IReportCache, RedisReportCache>();

        services.AddHttpClient<IAuthAdmin, SupabaseAuthAdmin>((http, sp) =>
        {
            http.BaseAddress = new Uri($"{(config["Auth:SupabaseUrl"] ?? "http://localhost").TrimEnd('/')}/");
            // Read lazily so the API still starts (and tests run) without the key; calls then fail with 401.
            http.DefaultRequestHeaders.Add("apikey", config["Auth:ServiceRoleKey"] ?? "");
            http.Timeout = TimeSpan.FromSeconds(10);
            return new SupabaseAuthAdmin(http, sp.GetRequiredService<ILogger<SupabaseAuthAdmin>>(), config["Notifications:AppUrl"] ?? "http://localhost:3400");
        });
        services.AddHttpClient<IFileStorage, SupabaseStorage>(http =>
        {
            http.BaseAddress = new Uri($"{(config["Auth:SupabaseUrl"] ?? "http://localhost").TrimEnd('/')}/");
            http.DefaultRequestHeaders.Add("apikey", config["Auth:ServiceRoleKey"] ?? "");
            http.Timeout = TimeSpan.FromSeconds(15);
        });
        services.AddSingleton<IImageSanitizer, SkiaImageSanitizer>();
        services.AddSingleton<IAiContentDetector>(_ => (config["Ai:Provider"] ?? "none") switch
        {
            "none" => new DisabledAiContentDetector(),
            // The fake scores mean nothing; it must never reach real members.
            "fake" when config.GetValue<bool>("Ai:FakeAllowed") => new FakeAiContentDetector(),
            var p => throw new InvalidOperationException($"Ai:Provider '{p}' isn't available here. Use \"none\" until a provider is chosen (ADR 0006)."),
        });

        // Notifications (§6.7). Email provider is an owner decision (ADR 0007): "none" until chosen; "mailpit" is local only.
        var appUrl = config["Notifications:AppUrl"] ?? "http://localhost:3400";
        switch (config["Notifications:Email:Provider"] ?? "none")
        {
            case "none":
                services.AddSingleton<IEmailSender>(new DisabledEmailSender(appUrl));
                break;
            case "mailpit":
                services.AddHttpClient<IEmailSender, MailpitEmailSender>((http, _) =>
                {
                    http.BaseAddress = new Uri($"{(config["Notifications:Email:MailpitUrl"] ?? "http://127.0.0.1:55424").TrimEnd('/')}/");
                    return new MailpitEmailSender(http, appUrl, config["Notifications:Email:From"] ?? "no-reply@timecheck.test");
                });
                break;
            case var p:
                throw new InvalidOperationException($"Notifications:Email:Provider '{p}' isn't available. Use \"none\" until a provider is chosen (ADR 0007).");
        }
        // Push is on when both VAPID keys are configured.
        if (config["Notifications:Push:PublicKey"] is { Length: > 0 } pub && config["Notifications:Push:PrivateKey"] is { Length: > 0 } priv)
            services.AddHttpClient<IPushSender, WebPushSender>((http, _) =>
                new WebPushSender(http, pub, priv, config["Notifications:Push:Subject"] ?? "mailto:no-reply@timecheck.test"));
        else services.AddSingleton<IPushSender, DisabledPushSender>();
        return services;
    }

    private static readonly NpgsqlNullNameTranslator NullTranslator = new();

    /// <summary>
    /// The API goes through Supavisor in transaction mode, which can't keep server-side prepared statements:
    /// put "Max Auto Prepare=0;No Reset On Close=true" in the connection string there (ADR 0001).
    /// </summary>
    private static NpgsqlDataSource BuildDataSource(string connectionString)
    {
        var b = new NpgsqlDataSourceBuilder(connectionString);
        // Enums must be mapped on the data source too, not only in the EF model.
        b.MapEnum<UserRole>("timecheck.user_role", NullTranslator);
        b.MapEnum<MemberStatus>("timecheck.member_status", NullTranslator);
        b.MapEnum<Gender>("timecheck.gender", NullTranslator);
        b.MapEnum<EventCategory>("timecheck.event_category", NullTranslator);
        b.MapEnum<EventCadence>("timecheck.event_cadence", NullTranslator);
        b.MapEnum<EventScope>("timecheck.event_scope", NullTranslator);
        b.MapEnum<AttendanceStatus>("timecheck.attendance_status", NullTranslator);
        b.MapEnum<DevotionSlot>("timecheck.devotion_slot", NullTranslator);
        b.MapEnum<AiStatus>("timecheck.ai_status", NullTranslator);
        b.MapEnum<InviteStatus>("timecheck.invite_status", NullTranslator);
        b.MapEnum<ReportJobStatus>("timecheck.report_job_status", NullTranslator);
        return b.Build();
    }

    /// <summary>Accepts "host:port,..." or a redis:// / rediss:// URL (Render Key Value gives a URL).</summary>
    public static ConfigurationOptions RedisConfiguration(IConfiguration config)
    {
        var raw = config["Redis:Configuration"] ?? "localhost:6379";
        ConfigurationOptions options;
        if (Uri.TryCreate(raw, UriKind.Absolute, out var uri) && uri.Scheme is "redis" or "rediss")
        {
            options = ConfigurationOptions.Parse($"{uri.Host}:{(uri.Port > 0 ? uri.Port : 6379)}");
            options.Ssl = uri.Scheme == "rediss";
            var userInfo = uri.UserInfo.Split(':', 2);
            if (userInfo.Length == 2) { options.User = Uri.UnescapeDataString(userInfo[0]); options.Password = Uri.UnescapeDataString(userInfo[1]); }
            else if (userInfo[0].Length > 0) options.Password = Uri.UnescapeDataString(userInfo[0]);
        }
        else
        {
            options = ConfigurationOptions.Parse(raw);
        }
        options.AbortOnConnectFail = false; // start even if Redis is briefly down; readiness check reports it
        return options;
    }
}
