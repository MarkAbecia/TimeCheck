using Hangfire;
using Hangfire.PostgreSql;
using Serilog;
using Serilog.Formatting.Compact;
using TimeCheck.Application.Features.Devotions;
using TimeCheck.Application.Features.Invites;
using TimeCheck.Application.Features.Notifications;
using TimeCheck.Application.Features.Privacy;
using TimeCheck.Application.Features.Events;
using TimeCheck.Application.Features.Reports;
using TimeCheck.Infrastructure;
using TimeCheck.Infrastructure.Persistence;

var builder = Host.CreateApplicationBuilder(args);

builder.Services.AddSerilog((_, lc) => lc
    .ReadFrom.Configuration(builder.Configuration)
    .Enrich.FromLogContext()
    .Destructure.With<TimeCheck.Api.Infrastructure.PiiMaskingPolicy>()
    .WriteTo.Console(new RenderedCompactJsonFormatter()));

builder.Services.AddInfrastructure(builder.Configuration);
builder.Services.AddSingleton<ITenantScope, AllChurchesTenantScope>();
builder.Services.AddScoped<EventGenerator>();
builder.Services.AddScoped<DevotionChecker>();
builder.Services.AddScoped<DevotionReminders>();
builder.Services.AddScoped<InvitePurge>();
builder.Services.AddScoped<InviteReminders>();
builder.Services.AddScoped<NotificationDelivery>();
builder.Services.AddScoped<AttendanceReminders>();
builder.Services.AddScoped<ReportBuilder>();
builder.Services.AddScoped<ReportExports>();
builder.Services.AddScoped<PersonEraser>();
builder.Services.AddScoped<RetentionJob>();

// Hangfire needs a session-mode (or direct) connection, not the transaction-mode pooler.
var hangfireConnection = builder.Configuration.GetConnectionString("Hangfire")
    ?? throw new InvalidOperationException("ConnectionStrings:Hangfire is required.");
builder.Services.AddHangfire(c => c
    .UseSimpleAssemblyNameTypeSerializer()
    .UseRecommendedSerializerSettings()
    .UsePostgreSqlStorage(o => o.UseNpgsqlConnection(hangfireConnection), new PostgreSqlStorageOptions { SchemaName = "timecheck_hangfire" }));
builder.Services.AddHangfireServer(o => o.WorkerCount = Math.Max(2, Environment.ProcessorCount));

var host = builder.Build();

// Recurring jobs.
// Event generation: shortly after midnight Manila time, and once at start-up so a fresh deploy has its next 14 days.
var jobs = host.Services.GetRequiredService<IRecurringJobManager>();
jobs.AddOrUpdate<EventGenerator>("generate-events", g => g.GenerateAsync(EventGenerator.DaysAhead, CancellationToken.None), "10 0 * * *",
    new RecurringJobOptions { TimeZone = TimeZoneInfo.FindSystemTimeZoneById("Asia/Manila") });
jobs.Trigger("generate-events");
// AI detection every minute, so a score shows within 60 s of upload (§6.3); reminders check every 15 minutes.
jobs.AddOrUpdate<DevotionChecker>("check-devotions", c => c.RunAsync(CancellationToken.None), Cron.Minutely());
jobs.AddOrUpdate<DevotionReminders>("devotion-reminders", r => r.RunAsync(CancellationToken.None), "*/15 * * * *");
// Invites (§6.5): "did your guest come?" hourly, and unconverted guests erased after their purge date, nightly.
jobs.AddOrUpdate<InviteReminders>("invite-reminders", r => r.RunAsync(CancellationToken.None), Cron.Hourly());
jobs.AddOrUpdate<InvitePurge>("purge-invites", p => p.RunAsync(CancellationToken.None), "30 2 * * *",
    new RecurringJobOptions { TimeZone = TimeZoneInfo.FindSystemTimeZoneById("Asia/Manila") });
// Retention (§8.4): long-deactivated people erased, old audit rows removed, per church settings.
jobs.AddOrUpdate<RetentionJob>("retention", r => r.RunAsync(CancellationToken.None), "45 2 * * *",
    new RecurringJobOptions { TimeZone = TimeZoneInfo.FindSystemTimeZoneById("Asia/Manila") });
// Notifications (§6.7): the outbox every minute; "not marked yet" to leaders hourly.
jobs.AddOrUpdate<NotificationDelivery>("deliver-notifications", d => d.RunAsync(CancellationToken.None), Cron.Minutely());
jobs.AddOrUpdate<AttendanceReminders>("attendance-reminders", r => r.RunAsync(CancellationToken.None), Cron.Hourly());
jobs.AddOrUpdate<ReportExports>("report-exports", r => r.RunAsync(CancellationToken.None), Cron.Minutely());

await host.RunAsync();

/// <summary>The Worker processes every church; jobs scope their own queries by church_id.</summary>
internal sealed class AllChurchesTenantScope : ITenantScope
{
    public Guid? ChurchId => null;
}
