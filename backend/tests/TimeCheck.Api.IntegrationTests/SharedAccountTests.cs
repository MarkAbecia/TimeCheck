using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using AwesomeAssertions;

namespace TimeCheck.Api.IntegrationTests;

/// <summary>ADR 0010: one Supabase Auth account per person across every app on the shared project.</summary>
[Collection(ApiTestGroup.Name)]
public class SharedAccountTests(ApiFactory factory)
{
    private HttpClient Admin => factory.ClientFor(ApiFactory.AdminAuth, "aal2");
    private HttpClient Leader => factory.ClientFor(ApiFactory.LeaderAuth);

    /// <summary>A sign-in account that another app on the project already uses.</summary>
    private async Task<(Guid Auth, string Email)> OtherAppsAccount()
    {
        var auth = Guid.NewGuid();
        var email = $"shared{auth:N}@example.test";
        await factory.Scalar<int>($"""
            insert into auth.users (id, email) values ('{auth}', '{email}');
            insert into platform.apps (slug, name) values ('otherapp', 'Other app') on conflict do nothing;
            insert into platform.user_roles (auth_user_id, app_slug, role) values ('{auth}', 'otherapp', 'admin');
            select 1
            """);
        return (auth, email);
    }

    private Task<HttpResponseMessage> Register(string email) => Leader.PostAsJsonAsync($"/api/v1/groups/{ApiFactory.Group1}/members", new
    {
        firstName = "Shay", lastName = $"Reyes{Guid.NewGuid():N}"[..14], gender = "FEMALE", birthdate = "1995-03-04",
        mobile = $"0918{Random.Shared.Next(1000000, 9999999)}", email, address = "3 Rizal Ave",
    });

    [Fact]
    public async Task Registering_someone_who_uses_another_app_links_their_account_without_an_invite()
    {
        var (auth, email) = await OtherAppsAccount();

        var res = await Register(email);

        res.StatusCode.Should().Be(HttpStatusCode.Created, await res.Content.ReadAsStringAsync());
        var id = (await res.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("id").GetGuid();
        (await factory.Scalar<Guid>($"select auth_user_id from app_users where id = '{id}'")).Should().Be(auth);
        lock (factory.AuthAdmin.Invited) factory.AuthAdmin.Invited.Should().NotContain(email);
        (await factory.Scalar<bool>($"select must_change_password from app_users where id = '{id}'"))
            .Should().BeFalse("their password is shared with the other app; forcing a change would change it there too");
        (await factory.Scalar<string>($"select string_agg(app_slug || '=' || role, ',' order by app_slug) from platform.user_roles where auth_user_id = '{auth}'"))
            .Should().Be("otherapp=admin,timecheck=user");

        (await Register(email)).StatusCode.Should().Be(HttpStatusCode.Conflict, "one TimeCheck person per account");
    }

    [Fact]
    public async Task Erasing_someone_keeps_the_sign_in_account_another_app_still_uses()
    {
        var (auth, email) = await OtherAppsAccount();
        var created = await Register(email);
        created.StatusCode.Should().Be(HttpStatusCode.Created, await created.Content.ReadAsStringAsync());
        var id = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("id").GetGuid();

        (await Admin.PostAsJsonAsync($"/api/v1/members/{id}/active", new { active = false })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Admin.PostAsync($"/api/v1/members/{id}/erase", null)).StatusCode.Should().Be(HttpStatusCode.NoContent);

        lock (factory.AuthAdmin.Deleted) factory.AuthAdmin.Deleted.Should().NotContain(auth);
        (await factory.Scalar<long>($"select count(*) from auth.users where id = '{auth}'")).Should().Be(1);
        (await factory.Scalar<string>($"select string_agg(app_slug, ',') from platform.user_roles where auth_user_id = '{auth}'"))
            .Should().Be("otherapp");
    }
}
