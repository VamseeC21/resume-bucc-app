-- Close the three access-control holes confirmed on production.
-- Apply after 20261225120000_catch_up_production_public_schema.sql.
--
-- 1. access_token was readable by anon and authenticated through the games
--    SELECT policy, table grants, and get_default_application_game.
-- 2. Any signed-in user could insert their own game_members row, and
--    join_game_by_token did not check p_user_id = auth.uid() and was granted
--    to anon.
-- 3. get_combined_rankings, get_application_details, and
--    get_applications_for_grading were SECURITY DEFINER with no caller check
--    and were granted to anon.
-- 4. A signed-in user could update their own profiles.role, including to
--    admin, because "Users can update own profile" had no column restriction.
--
-- Every policy and function check this migration adds or rewrites reads the
-- caller through public.current_user_id(). Today that is auth.uid(). A later
-- auth-provider switch only has to change this one function.

CREATE OR REPLACE FUNCTION public.current_user_id()
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path TO 'public'
AS $$
  SELECT auth.uid();
$$;

CREATE OR REPLACE FUNCTION public.can_access_game(p_game_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT public.current_user_id() IS NOT NULL
    AND p_game_id IS NOT NULL
    AND (
      public.has_role(public.current_user_id(), 'admin')
      OR EXISTS (
        SELECT 1 FROM public.games g
        WHERE g.id = p_game_id AND g.created_by = public.current_user_id()
      )
      OR EXISTS (
        SELECT 1 FROM public.game_members m
        WHERE m.game_id = p_game_id AND m.user_id = public.current_user_id()
      )
      OR EXISTS (
        SELECT 1 FROM public.comparisons c
        WHERE c.game_id = p_game_id AND c.user_id = public.current_user_id()
      )
    );
$$;

CREATE OR REPLACE FUNCTION public.get_game_access_token(p_game_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_token text;
BEGIN
  IF public.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'not authorized';
  END IF;

  SELECT g.access_token INTO v_token
  FROM public.games g
  WHERE g.id = p_game_id
    AND (
      g.created_by = public.current_user_id()
      OR public.has_role(public.current_user_id(), 'admin')
    );

  IF v_token IS NULL THEN
    RAISE EXCEPTION 'not authorized';
  END IF;

  RETURN v_token;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_default_application_game()
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_game RECORD;
BEGIN
  SELECT id, name, created_at
  INTO v_game
  FROM games
  ORDER BY created_at DESC
  LIMIT 1;

  IF v_game IS NULL THEN
    RETURN json_build_object('error', 'No application period available');
  END IF;

  RETURN json_build_object(
    'id', v_game.id,
    'name', v_game.name,
    'created_at', v_game.created_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.join_game_by_token(p_access_token text, p_user_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_game RECORD;
BEGIN
  IF public.current_user_id() IS NULL OR p_user_id IS DISTINCT FROM public.current_user_id() THEN
    RETURN json_build_object('error', 'Not authenticated');
  END IF;

  SELECT id, name, created_by, created_at
  INTO v_game
  FROM games
  WHERE access_token = UPPER(p_access_token);

  IF v_game IS NULL THEN
    RETURN json_build_object('error', 'Invalid access token');
  END IF;

  INSERT INTO game_members (game_id, user_id)
  VALUES (v_game.id, public.current_user_id())
  ON CONFLICT (game_id, user_id) DO NOTHING;

  RETURN json_build_object(
    'id', v_game.id,
    'name', v_game.name
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_application_details(p_application_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_game_id uuid;
  v_result json;
BEGIN
  SELECT a.game_id INTO v_game_id
  FROM applications a
  WHERE a.id = p_application_id;

  IF v_game_id IS NULL THEN
    RETURN NULL;
  END IF;

  IF NOT public.can_access_game(v_game_id) THEN
    RAISE EXCEPTION 'not authorized for this cycle';
  END IF;

  SELECT json_build_object(
    'id', a.id,
    'game_id', a.game_id,
    'applicant_name', a.applicant_name,
    'applicant_email', a.applicant_email,
    'year', a.year,
    'expected_graduation_year', a.expected_graduation_year,
    'gender', a.gender,
    'major', a.major,
    'minor', a.minor,
    'college_of_primary_major', a.college_of_primary_major,
    'gpa', a.gpa,
    'act_score', a.act_score,
    'sat_score', a.sat_score,
    'military_affiliated', a.military_affiliated,
    'first_time_applying', a.first_time_applying,
    'how_did_you_hear', a.how_did_you_hear,
    'resume_id', a.resume_id,
    'profile_picture_path', a.profile_picture_path,
    'video_youtube_url', a.video_youtube_url,
    'video_question_2_choice', a.video_question_2_choice,
    'additional_info', a.additional_info,
    'submitted_at', a.submitted_at,
    'status', a.status
  )
  INTO v_result
  FROM applications a
  WHERE a.id = p_application_id;

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_applications_for_grading(
  p_game_id uuid,
  p_grader_id uuid,
  p_graded_only boolean DEFAULT false
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_result JSON;
BEGIN
  IF NOT public.can_access_game(p_game_id) THEN
    RAISE EXCEPTION 'not authorized for this cycle';
  END IF;

  IF p_grader_id IS DISTINCT FROM public.current_user_id()
     AND NOT public.has_role(public.current_user_id(), 'admin') THEN
    RAISE EXCEPTION 'not authorized for this cycle';
  END IF;

  IF p_graded_only THEN
    SELECT json_agg(
      json_build_object(
        'id', a.id,
        'first_name', a.first_name,
        'last_name', a.last_name,
        'applicant_name', COALESCE(a.applicant_name, a.first_name || ' ' || COALESCE(a.last_name, '')),
        'applicant_email', a.applicant_email,
        'year', a.year,
        'major', a.major,
        'profile_picture_path', a.profile_picture_path,
        'video_youtube_url', a.video_youtube_url,
        'video_question_2_choice', a.video_question_2_choice,
        'submitted_at', a.submitted_at,
        'graded', EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        ),
        'grade_count', (
          SELECT COUNT(*) FROM video_grades vg
          WHERE vg.application_id = a.id
        ),
        'is_graded_by_me', EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        )
      )
    )
    INTO v_result
    FROM (
      SELECT a.* FROM applications a
      WHERE a.game_id = p_game_id
        AND EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        )
      ORDER BY a.submitted_at DESC
    ) a;
  ELSE
    SELECT json_agg(
      json_build_object(
        'id', a.id,
        'first_name', a.first_name,
        'last_name', a.last_name,
        'applicant_name', COALESCE(a.applicant_name, a.first_name || ' ' || COALESCE(a.last_name, '')),
        'applicant_email', a.applicant_email,
        'year', a.year,
        'major', a.major,
        'profile_picture_path', a.profile_picture_path,
        'video_youtube_url', a.video_youtube_url,
        'video_question_2_choice', a.video_question_2_choice,
        'submitted_at', a.submitted_at,
        'graded', EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        ),
        'grade_count', (
          SELECT COUNT(*) FROM video_grades vg
          WHERE vg.application_id = a.id
        ),
        'is_graded_by_me', EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        )
      )
    )
    INTO v_result
    FROM (
      SELECT a.* FROM applications a
      WHERE a.game_id = p_game_id
      ORDER BY
        CASE WHEN (
          SELECT COUNT(*) FROM video_grades vg
          WHERE vg.application_id = a.id
        ) >= 3 THEN 1 ELSE 0 END,
        CASE WHEN EXISTS (
          SELECT 1 FROM video_grades vg
          WHERE vg.application_id = a.id AND vg.grader_id = p_grader_id
        ) THEN 1 ELSE 0 END,
        a.submitted_at DESC
    ) a;
  END IF;

  RETURN COALESCE(v_result, '[]'::json);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_combined_rankings(p_game_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_result JSON;
BEGIN
  IF NOT public.can_access_game(p_game_id) THEN
    RAISE EXCEPTION 'not authorized for this cycle';
  END IF;

  WITH video_stats AS (
    SELECT
      vg.application_id,
      AVG(vg.question_1_score + vg.question_2_score)::DOUBLE PRECISION as avg_score,
      COUNT(*)::INTEGER as grade_count
    FROM video_grades vg
    JOIN applications a ON a.id = vg.application_id
    WHERE vg.game_id = p_game_id
      AND a.resume_id IS NOT NULL
      AND EXISTS (
        SELECT 1 FROM resumes r
        JOIN elo_ratings er ON er.resume_id = r.id
        WHERE r.id = a.resume_id
      )
    GROUP BY vg.application_id
  ),
  elo_min_max AS (
    SELECT
      MIN(er.rating)::DOUBLE PRECISION as min_elo,
      MAX(er.rating)::DOUBLE PRECISION as max_elo
    FROM applications a
    JOIN resumes r ON r.id = a.resume_id
    JOIN elo_ratings er ON er.resume_id = r.id
    JOIN video_stats vs ON vs.application_id = a.id
    WHERE a.game_id = p_game_id
  ),
  video_min_max AS (
    SELECT
      MIN(avg_score)::DOUBLE PRECISION as min_video,
      MAX(avg_score)::DOUBLE PRECISION as max_video
    FROM video_stats
  ),
  normalized_data AS (
    SELECT
      a.id as application_id,
      a.first_name,
      a.last_name,
      a.applicant_email,
      a.year,
      a.major,
      a.gender,
      a.video_youtube_url,
      a.resume_id,
      r.pdf_path as resume_pdf_path,
      er.rating as elo_rating,
      vs.avg_score as video_avg_score,
      vs.grade_count as video_grade_count,
      CASE
        WHEN emm.max_elo > emm.min_elo THEN
          ((er.rating - emm.min_elo) / (emm.max_elo - emm.min_elo)) * 100
        ELSE 50.0
      END as elo_normalized,
      CASE
        WHEN vmm.max_video > vmm.min_video THEN
          ((vs.avg_score - vmm.min_video) / (vmm.max_video - vmm.min_video)) * 100
        ELSE 50.0
      END as video_normalized
    FROM applications a
    JOIN resumes r ON r.id = a.resume_id
    JOIN elo_ratings er ON er.resume_id = r.id
    JOIN video_stats vs ON vs.application_id = a.id
    CROSS JOIN elo_min_max emm
    CROSS JOIN video_min_max vmm
    WHERE a.game_id = p_game_id
      AND a.resume_id IS NOT NULL
      AND er.rating IS NOT NULL
      AND vs.grade_count > 0
  ),
  final_rankings AS (
    SELECT
      *,
      (elo_normalized * 0.60 + video_normalized * 0.40) as combined_score
    FROM normalized_data
  )
  SELECT json_agg(
    json_build_object(
      'application_id', application_id,
      'first_name', first_name,
      'last_name', last_name,
      'applicant_email', applicant_email,
      'year', year,
      'major', major,
      'gender', gender,
      'video_youtube_url', video_youtube_url,
      'resume_id', resume_id,
      'resume_pdf_path', resume_pdf_path,
      'elo_rating', elo_rating,
      'video_avg_score', video_avg_score,
      'video_grade_count', video_grade_count,
      'elo_normalized', elo_normalized,
      'video_normalized', video_normalized,
      'combined_score', combined_score
    )
  )
  INTO v_result
  FROM (
    SELECT * FROM final_rankings
    ORDER BY combined_score DESC
  ) ordered_rankings;

  RETURN COALESCE(v_result, '[]'::json);
END;
$$;

DROP POLICY IF EXISTS "Anyone can read games" ON public.games;
DROP POLICY IF EXISTS "Members creators and admins can read games" ON public.games;
-- Use the SECURITY DEFINER helper so this policy does not recurse through
-- game_members or comparisons policies that themselves read games.
CREATE POLICY "Members creators and admins can read games"
  ON public.games
  FOR SELECT
  TO authenticated
  USING (public.can_access_game(id));

DROP POLICY IF EXISTS "Users can add themselves as members" ON public.game_members;

-- Production policy "Users can update own profile" lets a signed-in user
-- update every column on their row, including role. The insert policy also
-- lets a user create their own row as admin if the profile is missing.
-- Keep name edits working for the current signup path, and stop users from
-- choosing role, id, or created_at.
DROP POLICY IF EXISTS "Users can update own profile" ON public.profiles;
CREATE POLICY "Users can update own profile"
  ON public.profiles
  FOR UPDATE
  TO authenticated
  USING (id = public.current_user_id())
  WITH CHECK (id = public.current_user_id());

DROP POLICY IF EXISTS "Users can insert own profile" ON public.profiles;
CREATE POLICY "Users can insert own profile"
  ON public.profiles
  FOR INSERT
  TO authenticated
  WITH CHECK (
    id = public.current_user_id()
    AND role = 'grader'::public.app_role
  );

REVOKE UPDATE ON TABLE public.profiles FROM anon, authenticated;
GRANT UPDATE (first_name, last_name) ON TABLE public.profiles TO authenticated;

REVOKE ALL ON TABLE public.games FROM anon;
REVOKE SELECT ON TABLE public.games FROM authenticated;
GRANT SELECT (id, name, created_by, created_at, updated_at)
  ON TABLE public.games TO authenticated;

REVOKE ALL ON FUNCTION public.current_user_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_id() TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.can_access_game(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_access_game(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_game_access_token(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_game_access_token(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_default_application_game() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_default_application_game() TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.join_game_by_token(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_game_by_token(text, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_application_details(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_application_details(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_applications_for_grading(uuid, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_applications_for_grading(uuid, uuid, boolean) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_combined_rankings(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_combined_rankings(uuid) TO authenticated, service_role;
