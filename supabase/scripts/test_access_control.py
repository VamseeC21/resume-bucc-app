#!/usr/bin/env python3
"""Rerunnable staging checks for access-control holes and required flows.

Uses only made-up local rows. Never point this at production.

  python3 supabase/scripts/test_access_control.py
"""

from __future__ import annotations

import json
import subprocess
import sys
import urllib.error
import urllib.request

DB = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"

ADMIN_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
CREATOR_ID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
MEMBER_ID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
OUTSIDER_ID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
GAME_A = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
GAME_B = "ffffffff-ffff-ffff-ffff-ffffffffffff"
APP_A = "12121212-1212-1212-1212-121212121212"
APP_B = "34343434-3434-3434-3434-343434343434"
PASSWORD = "staging-test-password"


def psql(sql: str, tuples_only: bool = True) -> str:
    cmd = ["psql", DB, "-v", "ON_ERROR_STOP=1"]
    if tuples_only:
        cmd.append("-At")
    cmd.extend(["-c", sql])
    return subprocess.check_output(cmd, text=True).strip()


def psql_as(role: str, user_id: str | None, sql: str) -> tuple[bool, str]:
    claims = ""
    if user_id:
        claims = (
            "SELECT set_config('request.jwt.claim.sub', '{uid}', true);"
            "SELECT set_config('request.jwt.claims', '{{\"role\":\"{role}\",\"sub\":\"{uid}\"}}', true);"
        ).format(uid=user_id, role=role)
    wrapped = f"""
BEGIN;
SET LOCAL ROLE {role};
{claims}
{sql}
ROLLBACK;
"""
    proc = subprocess.run(
        ["psql", DB, "-v", "ON_ERROR_STOP=1", "-At", "-c", wrapped],
        text=True,
        capture_output=True,
    )
    out = (proc.stdout or "") + (proc.stderr or "")
    return proc.returncode == 0, out


def fail(message: str) -> None:
    print(f"FAIL: {message}")
    sys.exit(1)


def ok(message: str) -> None:
    print(f"PASS: {message}")


def supabase_status() -> dict:
    return json.loads(subprocess.check_output(["supabase", "status", "--output", "json"], text=True))


def rest(url: str, key: str, method: str, path: str, body=None, token: str | None = None):
    data = None if body is None else json.dumps(body).encode()
    headers = {
        "apikey": key,
        "Authorization": f"Bearer {token or key}",
        "Content-Type": "application/json",
    }
    req = urllib.request.Request(url + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read().decode()
            return resp.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        try:
            parsed = json.loads(raw) if raw else None
        except Exception:
            parsed = raw
        return e.code, parsed


def login(url: str, anon: str, email: str) -> str:
    status, body = rest(
        url,
        anon,
        "POST",
        "/auth/v1/token?grant_type=password",
        {"email": email, "password": PASSWORD},
    )
    if status != 200 or not isinstance(body, dict) or not body.get("access_token"):
        fail(f"login failed for {email}: HTTP {status}")
    return body["access_token"]


def seed() -> None:
    psql(
        f"""
INSERT INTO auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
  confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current
)
SELECT v.instance_id, v.id, v.aud, v.role, v.email, v.encrypted_password, v.email_confirmed_at,
       v.raw_app_meta_data, v.raw_user_meta_data, v.created_at, v.updated_at,
       v.confirmation_token, v.recovery_token, v.email_change, v.email_change_token_new, v.email_change_token_current
FROM (VALUES
  ('00000000-0000-0000-0000-000000000000'::uuid, '{ADMIN_ID}'::uuid, 'authenticated', 'authenticated',
   'access-admin@example.test', crypt('{PASSWORD}', gen_salt('bf')), now(),
   '{{"provider":"email","providers":["email"]}}'::jsonb, '{{"first_name":"Access","last_name":"Admin"}}'::jsonb,
   now(), now(), '', '', '', '', ''),
  ('00000000-0000-0000-0000-000000000000'::uuid, '{CREATOR_ID}'::uuid, 'authenticated', 'authenticated',
   'access-creator@example.test', crypt('{PASSWORD}', gen_salt('bf')), now(),
   '{{"provider":"email","providers":["email"]}}'::jsonb, '{{"first_name":"Access","last_name":"Creator"}}'::jsonb,
   now(), now(), '', '', '', '', ''),
  ('00000000-0000-0000-0000-000000000000'::uuid, '{MEMBER_ID}'::uuid, 'authenticated', 'authenticated',
   'access-member@example.test', crypt('{PASSWORD}', gen_salt('bf')), now(),
   '{{"provider":"email","providers":["email"]}}'::jsonb, '{{"first_name":"Access","last_name":"Member"}}'::jsonb,
   now(), now(), '', '', '', '', ''),
  ('00000000-0000-0000-0000-000000000000'::uuid, '{OUTSIDER_ID}'::uuid, 'authenticated', 'authenticated',
   'access-outsider@example.test', crypt('{PASSWORD}', gen_salt('bf')), now(),
   '{{"provider":"email","providers":["email"]}}'::jsonb, '{{"first_name":"Access","last_name":"Outsider"}}'::jsonb,
   now(), now(), '', '', '', '', '')
) AS v(instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
       raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
       confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current)
WHERE NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = v.id);

INSERT INTO auth.identities (
  user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at
)
SELECT u.id,
       jsonb_build_object('sub', u.id::text, 'email', u.email),
       'email', u.id::text, now(), now(), now()
FROM auth.users u
WHERE u.email LIKE 'access-%@example.test'
  AND NOT EXISTS (
    SELECT 1 FROM auth.identities i WHERE i.user_id = u.id AND i.provider = 'email'
  );

UPDATE public.profiles SET role = 'admin' WHERE id = '{ADMIN_ID}';
UPDATE public.profiles SET role = 'grader' WHERE id IN ('{CREATOR_ID}', '{MEMBER_ID}', '{OUTSIDER_ID}');

DELETE FROM public.video_grades WHERE application_id IN ('{APP_A}', '{APP_B}');
DELETE FROM public.applications WHERE id IN ('{APP_A}', '{APP_B}')
  OR applicant_email IN ('apply.flow@example.test', 'outsider.apply@example.test');
DELETE FROM public.resumes WHERE game_id IN ('{GAME_A}', '{GAME_B}');
DELETE FROM public.comparisons WHERE game_id IN ('{GAME_A}', '{GAME_B}');
DELETE FROM public.game_members WHERE game_id IN ('{GAME_A}', '{GAME_B}');
DELETE FROM public.applications WHERE applicant_email LIKE '%@example.test';
DELETE FROM public.resumes WHERE pdf_path LIKE 'staging-%';
DELETE FROM public.games WHERE id IN ('{GAME_A}', '{GAME_B}')
  OR access_token IN ('CYCLEAAA', 'CYCLEBBB', 'STAGE001')
  OR name LIKE 'Staging %'
  OR name LIKE 'Access Cycle %';

INSERT INTO public.games (id, name, access_token, created_by, created_at) VALUES
  ('{GAME_A}', 'Access Cycle A', 'CYCLEAAA', '{CREATOR_ID}', now() - interval '1 hour'),
  ('{GAME_B}', 'Access Cycle B', 'CYCLEBBB', '{CREATOR_ID}', now());

INSERT INTO public.applications (
  id, game_id, applicant_name, first_name, last_name, applicant_email,
  year, major, video_youtube_url, video_question_2_choice
) VALUES
  ('{APP_A}', '{GAME_A}', 'Ann Applicant', 'Ann', 'Applicant', 'ann.a@example.test',
   'Junior', 'Finance', 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', 'A'),
  ('{APP_B}', '{GAME_B}', 'Ben Applicant', 'Ben', 'Applicant', 'ben.b@example.test',
   'Senior', 'Economics', 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', 'B');
"""
    )


def expect_denied(role: str, user_id: str | None, sql: str, label: str) -> None:
    succeeded, out = psql_as(role, user_id, sql)
    if succeeded:
        fail(f"{label} unexpectedly succeeded: {out}")
    ok(label)


def expect_ok(role: str, user_id: str | None, sql: str, label: str, must_contain: str | None = None) -> str:
    succeeded, out = psql_as(role, user_id, sql)
    if not succeeded:
        fail(f"{label} failed: {out}")
    if must_contain is not None and must_contain not in out:
        fail(f"{label} missing {must_contain!r}: {out}")
    ok(label)
    return out


def main() -> None:
    seed()
    helper = psql(
        "SELECT pg_get_functiondef('public.current_user_id()'::regprocedure);"
    )
    if "auth.uid()" not in helper:
        fail("current_user_id() does not return auth.uid()")
    leftover = psql(
        """
        SELECT count(*)
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.proname IN (
            'can_access_game',
            'get_game_access_token',
            'join_game_by_token',
            'get_application_details',
            'get_applications_for_grading',
            'get_combined_rankings'
          )
          AND pg_get_functiondef(p.oid) LIKE '%auth.uid()%';
        """
    )
    if leftover != "0":
        fail("an access-fix function still calls auth.uid() directly")
    policy = psql(
        """
        SELECT pg_get_expr(polqual, polrelid)
        FROM pg_policy
        WHERE polname = 'Members creators and admins can read games';
        """
    )
    if "can_access_game" not in policy or "auth.uid()" in policy:
        fail(f"games SELECT policy does not go through the access helper: {policy}")
    ok("access-fix checks read the caller through current_user_id()")

    status = supabase_status()
    url = status["API_URL"].rstrip("/")
    anon = status["ANON_KEY"]

    # Hole 1: tokens are not readable by anon or a random signed-in user.
    anon_games_status, anon_games = rest(url, anon, "GET", "/rest/v1/games?select=id,name,access_token")
    if anon_games_status == 200 and anon_games:
        fail(f"anon could read games: {anon_games}")
    ok("anon cannot read games or access tokens")

    outsider_jwt = login(url, anon, "access-outsider@example.test")
    expect_ok(
        "authenticated",
        OUTSIDER_ID,
        "SELECT public.current_user_id();",
        "current_user_id() returns the signed-in user",
        OUTSIDER_ID,
    )
    st, outsider_games = rest(
        url, anon, "GET", "/rest/v1/games?select=id,name,access_token", token=outsider_jwt
    )
    if st == 200 and isinstance(outsider_games, list) and any(
        g.get("id") in (GAME_A, GAME_B) or g.get("access_token") for g in outsider_games
    ):
        fail(f"outsider read cycle rows or tokens: {outsider_games}")
    ok("authenticated outsider cannot read other cycles or tokens")

    st, default_game = rest(url, anon, "POST", "/rest/v1/rpc/get_default_application_game", {})
    if st != 200 or not isinstance(default_game, dict) or "access_token" in default_game:
        fail(f"get_default_application_game leaked a token or failed: {st} {default_game}")
    if default_game.get("name") != "Access Cycle B":
        fail(f"default application game was not the newest made-up cycle: {default_game}")
    ok("get_default_application_game returns the newest cycle without a token")

    expect_denied(
        "authenticated",
        CREATOR_ID,
        "SELECT access_token FROM public.games;",
        "creator table SELECT cannot read access_token",
    )
    expect_ok(
        "authenticated",
        CREATOR_ID,
        f"SELECT public.get_game_access_token('{GAME_A}');",
        "creator can read their cycle token through the admin RPC",
        "CYCLEAAA",
    )
    expect_denied(
        "authenticated",
        OUTSIDER_ID,
        f"SELECT public.get_game_access_token('{GAME_A}');",
        "outsider cannot read a cycle token through the admin RPC",
    )

    # Hole 2: self-join without a token is closed; token join still works for the caller.
    expect_denied(
        "authenticated",
        OUTSIDER_ID,
        f"INSERT INTO public.game_members (game_id, user_id) VALUES ('{GAME_A}', '{OUTSIDER_ID}');",
        "authenticated user cannot self-join a cycle by inserting game_members",
    )
    expect_denied(
        "anon",
        None,
        f"SELECT public.join_game_by_token('CYCLEAAA', '{OUTSIDER_ID}');",
        "anon cannot call join_game_by_token",
    )
    expect_ok(
        "authenticated",
        OUTSIDER_ID,
        f"SELECT public.join_game_by_token('CYCLEAAA', '{MEMBER_ID}');",
        "join_game_by_token rejects a mismatched p_user_id",
        "Not authenticated",
    )
    member_count = psql(
        f"SELECT count(*) FROM public.game_members WHERE game_id = '{GAME_A}' AND user_id = '{MEMBER_ID}';"
    )
    if member_count != "0":
        fail("mismatched join inserted membership for another user")

    member_jwt = login(url, anon, "access-member@example.test")
    st, join_result = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/join_game_by_token",
        {"p_access_token": "CYCLEAAA", "p_user_id": MEMBER_ID},
        token=member_jwt,
    )
    if st != 200 or not isinstance(join_result, dict) or join_result.get("id") != GAME_A:
        fail(f"reviewer join with a valid token failed: {st} {join_result}")
    ok("reviewer can join a cycle with a valid token")

    st, bad_join = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/join_game_by_token",
        {"p_access_token": "CYCLEAAA", "p_user_id": OUTSIDER_ID},
        token=member_jwt,
    )
    if st == 200 and isinstance(bad_join, dict) and not bad_join.get("error"):
        fail(f"join accepted a p_user_id that was not the caller: {bad_join}")
    ok("join_game_by_token rejects joining as a different user")

    # Hole 3: ranking and grading RPCs are closed to anon and outsiders.
    for fn, payload in (
        ("get_combined_rankings", {"p_game_id": GAME_A}),
        ("get_application_details", {"p_application_id": APP_A}),
        (
            "get_applications_for_grading",
            {"p_game_id": GAME_A, "p_grader_id": OUTSIDER_ID, "p_graded_only": False},
        ),
    ):
        st, body = rest(url, anon, "POST", f"/rest/v1/rpc/{fn}", payload)
        if st == 200:
            fail(f"anon could call {fn}: {body}")
        ok(f"anon cannot call {fn}")

        st, body = rest(url, anon, "POST", f"/rest/v1/rpc/{fn}", payload, token=outsider_jwt)
        if st == 200:
            fail(f"outsider could call {fn}: {body}")
        ok(f"outsider cannot call {fn} for a cycle they do not belong to")

    st, grading = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/get_applications_for_grading",
        {"p_game_id": GAME_A, "p_grader_id": MEMBER_ID, "p_graded_only": False},
        token=member_jwt,
    )
    if st != 200 or not isinstance(grading, list) or not any(row.get("id") == APP_A for row in grading):
        fail(f"member grader could not read their cycle: {st} {grading}")
    if any(row.get("id") == APP_B for row in grading):
        fail("member grader saw applications from another cycle")
    ok("grader can read applications only for a cycle they belong to")

    st, other = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/get_applications_for_grading",
        {"p_game_id": GAME_B, "p_grader_id": MEMBER_ID, "p_graded_only": False},
        token=member_jwt,
    )
    if st == 200:
        fail(f"grader read a cycle they do not belong to: {other}")
    ok("grader cannot read a cycle they do not belong to")

    st, details = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/get_application_details",
        {"p_application_id": APP_A},
        token=member_jwt,
    )
    if st != 200 or not isinstance(details, dict) or details.get("id") != APP_A:
        fail(f"member interviewer/grader could not read application details: {st} {details}")
    ok("member can read application details for their cycle")

    st, other_details = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/get_application_details",
        {"p_application_id": APP_B},
        token=member_jwt,
    )
    if st == 200:
        fail(f"member read application details from another cycle: {other_details}")
    ok("member cannot read application details from another cycle")

    creator_jwt = login(url, anon, "access-creator@example.test")
    admin_jwt = login(url, anon, "access-admin@example.test")
    for label, jwt in (("creator", creator_jwt), ("admin", admin_jwt)):
        st, rankings = rest(
            url,
            anon,
            "POST",
            "/rest/v1/rpc/get_combined_rankings",
            {"p_game_id": GAME_A},
            token=jwt,
        )
        if st != 200:
            fail(f"{label} could not load combined rankings: {st} {rankings}")
        ok(f"{label} admin view can load combined rankings")

        st, token = rest(
            url,
            anon,
            "POST",
            "/rest/v1/rpc/get_game_access_token",
            {"p_game_id": GAME_A},
            token=jwt,
        )
        if st != 200 or token != "CYCLEAAA":
            fail(f"{label} could not load the cycle token for the admin view: {st}")
        ok(f"{label} can load the cycle token for the admin view")

    st, admin_games = rest(
        url,
        anon,
        "GET",
        f"/rest/v1/games?select=id,name,created_by,created_at&created_by=eq.{CREATOR_ID}",
        token=admin_jwt,
    )
    if st != 200 or not isinstance(admin_games, list) or len(admin_games) < 2:
        fail(f"admin could not list cycles: {st} {admin_games}")
    ok("admin can list cycles without selecting access_token from the table")

    profile_policy = psql(
        """
        SELECT coalesce(pg_get_expr(polqual, polrelid), '') || ' ' || coalesce(pg_get_expr(polwithcheck, polrelid), '')
        FROM pg_policy
        WHERE polname = 'Users can update own profile';
        """
    )
    if "current_user_id" not in profile_policy or "auth.uid()" in profile_policy:
        fail(f"profile update policy does not go through current_user_id(): {profile_policy}")
    ok("profile update policy reads the caller through current_user_id()")

    expect_denied(
        "authenticated",
        OUTSIDER_ID,
        f"UPDATE public.profiles SET role = 'admin' WHERE id = '{OUTSIDER_ID}';",
        "signed-in user cannot raise their own role",
    )
    role_after = psql(
        f"SELECT role FROM public.profiles WHERE id = '{OUTSIDER_ID}';"
    )
    if role_after != "grader":
        fail(f"outsider role changed to {role_after}")
    ok("signed-in user role stays grader after a self-promotion attempt")

    expect_ok(
        "authenticated",
        OUTSIDER_ID,
        f"UPDATE public.profiles SET first_name = 'Pat', last_name = 'Outsider' WHERE id = '{OUTSIDER_ID}';",
        "signed-in user can still update their own name",
    )
    before_name = psql(f"SELECT first_name FROM public.profiles WHERE id = '{MEMBER_ID}';")
    succeeded, other_update = psql_as(
        "authenticated",
        OUTSIDER_ID,
        f"UPDATE public.profiles SET first_name = 'Nope' WHERE id = '{MEMBER_ID}';",
    )
    after_name = psql(f"SELECT first_name FROM public.profiles WHERE id = '{MEMBER_ID}';")
    if not succeeded or "UPDATE 0" not in other_update or after_name != before_name:
        fail(f"signed-in user changed another user's profile: {other_update} {after_name}")
    ok("signed-in user cannot update another user's profile")
    psql(f"DELETE FROM public.profiles WHERE id = '{OUTSIDER_ID}';")
    expect_denied(
        "authenticated",
        OUTSIDER_ID,
        f"INSERT INTO public.profiles (id, role, first_name, last_name) VALUES ('{OUTSIDER_ID}', 'admin', 'Pat', 'Outsider');",
        "signed-in user cannot insert their own profile as admin",
    )
    expect_ok(
        "authenticated",
        OUTSIDER_ID,
        f"INSERT INTO public.profiles (id, role, first_name, last_name) VALUES ('{OUTSIDER_ID}', 'grader', 'Pat', 'Outsider');",
        "signed-in user can insert their own profile as grader",
    )
    psql(
        f"""
        INSERT INTO public.profiles (id, role, first_name, last_name)
        VALUES ('{OUTSIDER_ID}', 'grader', 'Pat', 'Outsider')
        ON CONFLICT (id) DO UPDATE SET role = 'grader';
        """
    )

    st, role_patch = rest(
        url,
        anon,
        "PATCH",
        f"/rest/v1/profiles?id=eq.{OUTSIDER_ID}",
        {"role": "admin"},
        token=outsider_jwt,
    )
    if st in (200, 204):
        fail(f"REST profile role update succeeded: {st} {role_patch}")
    ok("REST cannot raise the caller's own role")

    # Apply flow: anonymous submit into the newest made-up cycle.
    st, submit = rest(
        url,
        anon,
        "POST",
        "/rest/v1/rpc/submit_application",
        {
            "p_applicant_first_name": "Apply",
            "p_applicant_last_name": "Flow",
            "p_applicant_email": "apply.flow@example.test",
            "p_year": "Junior",
            "p_expected_graduation_year": "2028",
            "p_gender": None,
            "p_major": "Computer Science",
            "p_minor": None,
            "p_college_of_primary_major": "Engineering",
            "p_gpa": "3.5",
            "p_act_score": None,
            "p_sat_score": None,
            "p_military_affiliated": "No",
            "p_first_time_applying": "Yes",
            "p_how_did_you_hear": "Staging access test",
            "p_resume_path": "staging-apply-flow.pdf",
            "p_profile_picture_path": None,
            "p_video_youtube_url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "p_video_question_2_choice": "A",
            "p_additional_info": None,
        },
    )
    if st != 200 or not isinstance(submit, dict) or submit.get("success") is not True:
        fail(f"Apply submit_application failed: {st} {submit}")
    landed = psql(
        "SELECT game_id FROM public.applications WHERE applicant_email = 'apply.flow@example.test';"
    )
    if landed != GAME_B:
        fail(f"Apply submit landed on {landed}, expected newest cycle {GAME_B}")
    ok("applicant can submit through the Apply RPC the way the page does today")

    print("All access-control checks passed.")


if __name__ == "__main__":
    main()
