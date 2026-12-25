-- Catch up a database built from earlier repo migrations to the production
-- public schema captured on 2026-12-25.
--
-- Why this is additive rather than a replacement baseline:
-- production already applied the historical migrations (or equivalent
-- dashboard changes). Replacing that history would desynchronize
-- supabase_migrations.schema_migrations. This file is idempotent: a fresh
-- clone runs the old migrations, then this catch-up; production can apply
-- the same file later and end at the same public schema.
--
-- This catch-up restores the live schema, including the access-control
-- holes that exist on production today. The following migration closes
-- those holes. Do not treat this file as the desired security posture.

-- Table drift left by migrations that added game_id as nullable.
-- Production has these columns NOT NULL, plus this comparisons index.
ALTER TABLE public.comparisons ALTER COLUMN game_id SET NOT NULL;
ALTER TABLE public.resumes ALTER COLUMN game_id SET NOT NULL;
CREATE INDEX IF NOT EXISTS idx_comparisons_user_game
  ON public.comparisons USING btree (user_id, game_id);

-- Old overloads left by the first migrations. Production no longer has them.
DROP FUNCTION IF EXISTS public.get_next_pair(uuid);
DROP FUNCTION IF EXISTS public.get_user_comparison_count(uuid);
DROP FUNCTION IF EXISTS public.submit_comparison(uuid, uuid, uuid, uuid);
DROP FUNCTION IF EXISTS public._r2_section_raw_sum(jsonb, text);

CREATE OR REPLACE FUNCTION "public"."assign_candidate_number"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.candidate_number IS NULL THEN
    SELECT COALESCE(MAX(candidate_number), 1000) + 1 INTO NEW.candidate_number
    FROM applications WHERE game_id = NEW.game_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."check_game_exists"("p_game_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_exists BOOLEAN;
BEGIN
  IF p_game_id IS NULL THEN
    RETURN false;
  END IF;
  SELECT EXISTS(SELECT 1 FROM public.games WHERE id = p_game_id) INTO v_exists;
  RETURN COALESCE(v_exists, false);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."check_resume_exists"("p_resume_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_exists BOOLEAN;
BEGIN
  IF p_resume_id IS NULL THEN
    RETURN false;
  END IF;
  SELECT EXISTS(SELECT 1 FROM public.resumes WHERE id = p_resume_id) INTO v_exists;
  RETURN COALESCE(v_exists, false);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."create_game"("p_name" "text", "p_created_by" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_access_token TEXT;
BEGIN
  -- Validate inputs
  IF p_name IS NULL OR trim(p_name) = '' THEN
    RETURN json_build_object('error', 'Game name is required');
  END IF;

  IF p_created_by IS NULL THEN
    RETURN json_build_object('error', 'User ID is required');
  END IF;

  -- Generate unique access token
  LOOP
    v_access_token := generate_access_token();
    EXIT WHEN NOT EXISTS (SELECT 1 FROM games WHERE access_token = v_access_token);
  END LOOP;

  -- Create game (SECURITY DEFINER bypasses RLS, but we still need to respect WITH CHECK)
  BEGIN
    INSERT INTO games (name, access_token, created_by)
    VALUES (p_name, v_access_token, p_created_by)
    RETURNING id INTO v_game_id;
  EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object('error', 'Failed to create game: ' || SQLERRM);
  END;

  RETURN json_build_object(
    'id', v_game_id,
    'name', p_name,
    'access_token', v_access_token,
    'created_by', p_created_by
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."generate_access_token"() RETURNS "text"
    LANGUAGE "sql"
    AS $$
  SELECT upper(substring(md5(random()::text || clock_timestamp()::text) from 1 for 8));
$$;

CREATE OR REPLACE FUNCTION "public"."get_application_details"("p_application_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
BEGIN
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

CREATE OR REPLACE FUNCTION "public"."get_application_interview_scores"("p_application_id" "uuid", "p_round" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_result JSON;
BEGIN
  SELECT game_id INTO v_game_id FROM applications WHERE id = p_application_id;
  IF v_game_id IS NULL THEN
    RETURN json_build_object('error', 'Application not found');
  END IF;

  IF NOT (
    v_game_id IN (SELECT game_id FROM game_members WHERE user_id = auth.uid())
    OR v_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
    OR public.has_role(auth.uid(), 'admin')
  ) THEN
    RETURN json_build_object('error', 'Not authorized');
  END IF;

  SELECT json_agg(
    json_build_object(
      'interviewer_id', ist.interviewer_id,
      'interviewer_name', COALESCE(NULLIF(TRIM(p.first_name || ' ' || COALESCE(p.last_name, '')), ''), 'Unknown'),
      'co_interviewer_name', ist.co_interviewer_name,
      'room_label', ist.room_label,
      'section_scores', ist.section_scores,
      'section_totals', ist.section_totals,
      'total_score', ist.total_score,
      'recommendation', ist.recommendation,
      'overall_impression', ist.overall_impression,
      'availability', ist.availability,
      'candidate_phone', ist.candidate_phone,
      'presentation_path', ist.presentation_path,
      'glaring_concerns', ist.glaring_concerns,
      'submitted_at', ist.submitted_at
    ) ORDER BY ist.submitted_at
  )
  INTO v_result
  FROM interview_scores ist
  LEFT JOIN profiles p ON p.id = ist.interviewer_id
  WHERE ist.application_id = p_application_id AND ist.round = p_round;

  RETURN COALESCE(v_result, '[]'::json);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_applications_for_grading"("p_game_id" "uuid", "p_grader_id" "uuid", "p_graded_only" boolean DEFAULT false) RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
BEGIN
  IF p_graded_only THEN
    -- Get only graded applications (by this grader)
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
    -- Get all applications with graded status and grade count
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

CREATE OR REPLACE FUNCTION "public"."get_combined_rankings"("p_game_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
BEGIN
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

CREATE OR REPLACE FUNCTION "public"."get_default_application_game"() RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game RECORD;
BEGIN
  -- Get most recent game
  SELECT id, name, access_token, created_at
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
    'access_token', v_game.access_token,
    'created_at', v_game.created_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_interview_roster"("p_game_id" "uuid", "p_round" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_prior_round TEXT;
  v_advance_count INTEGER;
  v_result JSON;
BEGIN
  IF NOT (
    p_game_id IN (SELECT game_id FROM game_members WHERE user_id = auth.uid())
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
    OR public.has_role(auth.uid(), 'admin')
  ) THEN
    RETURN json_build_object('error', 'Not authorized');
  END IF;

  v_prior_round := CASE p_round WHEN 'R1' THEN 'RESUME' WHEN 'R2' THEN 'R1' ELSE NULL END;
  IF v_prior_round IS NULL THEN
    RETURN json_build_object('error', 'Unknown round');
  END IF;

  SELECT advance_count INTO v_advance_count
  FROM round_cutoffs WHERE game_id = p_game_id AND round = v_prior_round;

  IF v_advance_count IS NULL THEN
    RETURN '[]'::json;
  END IF;

  RETURN (
    WITH ranked AS (
      SELECT rc.application_id, ROW_NUMBER() OVER (ORDER BY rc.sort_order) AS rnk
      FROM round_candidates rc
      WHERE rc.game_id = p_game_id AND rc.round = v_prior_round
    )
    SELECT COALESCE(json_agg(
      json_build_object(
        'id', a.id,
        'candidate_number', a.candidate_number,
        'first_name', a.first_name,
        'last_name', a.last_name,
        'applicant_name', a.applicant_name,
        'applicant_email', a.applicant_email,
        'year', a.year,
        'major', a.major,
        'resume_id', a.resume_id
      )
      ORDER BY a.candidate_number
    ), '[]'::json)
    FROM applications a
    JOIN ranked r ON r.application_id = a.id AND r.rnk <= v_advance_count
    WHERE a.game_id = p_game_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_next_pair"("p_user_id" "uuid", "p_game_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_resume_a RECORD;
  v_resume_b RECORD;
  v_pair_hash TEXT;
  v_attempts INTEGER := 0;
  v_max_attempts INTEGER := 50;
BEGIN
  SELECT r.id, r.name, r.grade, r.pdf_path, e.games
  INTO v_resume_a
  FROM resumes r
  JOIN elo_ratings e ON e.resume_id = r.id
  WHERE r.active = true AND r.game_id = p_game_id
  ORDER BY e.games ASC, random()
  LIMIT 1;

  IF v_resume_a IS NULL THEN
    RETURN json_build_object('error', 'No active resumes available in this game');
  END IF;

  LOOP
    SELECT r.id, r.name, r.grade, r.pdf_path, e.games
    INTO v_resume_b
    FROM resumes r
    JOIN elo_ratings e ON e.resume_id = r.id
    WHERE r.active = true 
      AND r.game_id = p_game_id
      AND r.id <> v_resume_a.id
    ORDER BY e.games ASC, random()
    LIMIT 1 OFFSET (v_attempts % 10);

    IF v_resume_b IS NULL THEN
      RETURN json_build_object('error', 'Not enough resumes for comparison in this game');
    END IF;

    IF v_resume_a.id < v_resume_b.id THEN
      v_pair_hash := v_resume_a.id::text || ':' || v_resume_b.id::text;
    ELSE
      v_pair_hash := v_resume_b.id::text || ':' || v_resume_a.id::text;
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM comparisons
      WHERE user_id = p_user_id 
        AND pair_hash = v_pair_hash 
        AND game_id = p_game_id
    ) THEN
      EXIT;
    END IF;

    v_attempts := v_attempts + 1;
    IF v_attempts >= v_max_attempts THEN
      RETURN json_build_object('error', 'No more pairs available for you to grade in this game');
    END IF;
  END LOOP;

  RETURN json_build_object(
    'resumeA', json_build_object(
      'id', v_resume_a.id,
      'name', v_resume_a.name,
      'grade', v_resume_a.grade,
      'pdfPath', v_resume_a.pdf_path
    ),
    'resumeB', json_build_object(
      'id', v_resume_b.id,
      'name', v_resume_b.name,
      'grade', v_resume_b.grade,
      'pdfPath', v_resume_b.pdf_path
    ),
    'pairHash', v_pair_hash
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_resume_deliberation"("p_game_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
  v_rankings JSON;
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RETURN json_build_object('error', 'Not authorized');
  END IF;

  v_rankings := public.get_combined_rankings(p_game_id);

  WITH ranking_lookup AS (
    SELECT
      (elem->>'application_id')::uuid AS application_id,
      (elem->>'elo_rating')::DOUBLE PRECISION AS elo_rating,
      (elem->>'video_avg_score')::DOUBLE PRECISION AS video_avg_score,
      (elem->>'video_grade_count')::INTEGER AS video_grade_count,
      (elem->>'elo_normalized')::DOUBLE PRECISION AS elo_normalized,
      (elem->>'video_normalized')::DOUBLE PRECISION AS video_normalized,
      (elem->>'combined_score')::DOUBLE PRECISION AS combined_score
    FROM json_array_elements(COALESCE(v_rankings, '[]'::json)) AS elem
  )
  SELECT json_agg(
    json_build_object(
      'round_candidate_id', rc.id,
      'application_id', a.id,
      'candidate_number', a.candidate_number,
      'first_name', a.first_name,
      'last_name', a.last_name,
      'applicant_email', a.applicant_email,
      'year', a.year,
      'major', a.major,
      'gender', a.gender,
      'video_youtube_url', a.video_youtube_url,
      'video_question_2_choice', a.video_question_2_choice,
      'resume_id', a.resume_id,
      'color', rc.color,
      'sort_order', rc.sort_order,
      'notes', rc.notes,
      'elo_rating', rl.elo_rating,
      'video_avg_score', rl.video_avg_score,
      'video_grade_count', rl.video_grade_count,
      'elo_normalized', rl.elo_normalized,
      'video_normalized', rl.video_normalized,
      'combined_score', rl.combined_score
    )
    ORDER BY rc.sort_order, a.submitted_at
  )
  INTO v_result
  FROM round_candidates rc
  JOIN applications a ON a.id = rc.application_id
  LEFT JOIN ranking_lookup rl ON rl.application_id = a.id
  WHERE rc.game_id = p_game_id AND rc.round = 'RESUME';

  RETURN COALESCE(v_result, '[]'::json);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_round_cutoffs"("p_game_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RETURN json_build_object('error', 'Not authorized');
  END IF;

  SELECT COALESCE(json_object_agg(round, advance_count), '{}'::json)
  INTO v_result
  FROM round_cutoffs
  WHERE game_id = p_game_id;

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_round_deliberation"("p_game_id" "uuid", "p_round" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_result JSON;
  v_rankings JSON;
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RETURN json_build_object('error', 'Not authorized');
  END IF;

  v_rankings := public.get_combined_rankings(p_game_id);

  WITH ranking_lookup AS (
    SELECT (elem.value->>'application_id')::uuid AS application_id, elem.rank::int AS application_rank
    FROM json_array_elements(COALESCE(v_rankings, '[]'::json)) WITH ORDINALITY AS elem(value, rank)
  ),
  score_agg AS (
    SELECT
      ist.application_id,
      AVG(ist.total_score)::DOUBLE PRECISION AS avg_score,
      COUNT(*)::INTEGER AS score_count,
      json_agg(
        json_build_object(
          'interviewer_id', ist.interviewer_id,
          'interviewer_name', COALESCE(NULLIF(TRIM(p.first_name || ' ' || COALESCE(p.last_name, '')), ''), 'Unknown'),
          'co_interviewer_name', ist.co_interviewer_name,
          'room_label', ist.room_label,
          'section_scores', ist.section_scores,
          'section_totals', ist.section_totals,
          'total_score', ist.total_score,
          'recommendation', ist.recommendation,
          'overall_impression', ist.overall_impression,
          'availability', ist.availability,
          'candidate_phone', ist.candidate_phone,
          'presentation_path', ist.presentation_path,
          'glaring_concerns', ist.glaring_concerns
        )
      ) AS details
    FROM interview_scores ist
    LEFT JOIN profiles p ON p.id = ist.interviewer_id
    WHERE ist.game_id = p_game_id AND ist.round = p_round
    GROUP BY ist.application_id
  ),
  r1_agg AS (
    SELECT application_id, AVG(total_score)::DOUBLE PRECISION AS r1_avg_score
    FROM interview_scores
    WHERE game_id = p_game_id AND round = 'R1'
    GROUP BY application_id
  )
  SELECT json_agg(
    json_build_object(
      'round_candidate_id', rc.id,
      'application_id', a.id,
      'candidate_number', a.candidate_number,
      'first_name', a.first_name,
      'last_name', a.last_name,
      'applicant_email', a.applicant_email,
      'year', a.year,
      'major', a.major,
      'gender', a.gender,
      'video_youtube_url', a.video_youtube_url,
      'resume_id', a.resume_id,
      'application_ranking', rl.application_rank,
      'was_in_r1', EXISTS (SELECT 1 FROM round_candidates x WHERE x.game_id = p_game_id AND x.round = 'R1' AND x.application_id = a.id),
      'was_in_r2', EXISTS (SELECT 1 FROM round_candidates x WHERE x.game_id = p_game_id AND x.round = 'R2' AND x.application_id = a.id),
      'color', rc.color,
      'sort_order', rc.sort_order,
      'notes', rc.notes,
      'avg_score', sa.avg_score,
      'score_count', sa.score_count,
      'scores', sa.details,
      'r1_avg_score', ra.r1_avg_score
    )
    ORDER BY rc.sort_order, a.submitted_at
  )
  INTO v_result
  FROM round_candidates rc
  JOIN applications a ON a.id = rc.application_id
  LEFT JOIN ranking_lookup rl ON rl.application_id = a.id
  LEFT JOIN score_agg sa ON sa.application_id = a.id
  LEFT JOIN r1_agg ra ON ra.application_id = a.id
  WHERE rc.game_id = p_game_id AND rc.round = p_round;

  RETURN COALESCE(v_result, '[]'::json);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."get_user_comparison_count"("p_user_id" "uuid", "p_game_id" "uuid") RETURNS integer
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT COUNT(*)::INTEGER 
  FROM comparisons 
  WHERE user_id = p_user_id AND game_id = p_game_id
$$;

CREATE OR REPLACE FUNCTION "public"."get_user_role"("_user_id" "uuid") RETURNS "public"."app_role"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT role FROM public.profiles WHERE id = _user_id
$$;

CREATE OR REPLACE FUNCTION "public"."handle_new_resume"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  INSERT INTO public.elo_ratings (resume_id, rating, games)
  VALUES (NEW.id, 1500, 0)
  ON CONFLICT (resume_id) DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  INSERT INTO public.profiles (id, role, first_name, last_name)
  VALUES (
    NEW.id, 
    'grader',
    COALESCE(NEW.raw_user_meta_data->>'first_name', NULL),
    COALESCE(NEW.raw_user_meta_data->>'last_name', NULL)
  )
  ON CONFLICT (id) DO UPDATE SET
    first_name = COALESCE(EXCLUDED.first_name, profiles.first_name),
    last_name = COALESCE(EXCLUDED.last_name, profiles.last_name);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = _user_id AND role = _role
  )
$$;

CREATE OR REPLACE FUNCTION "public"."is_game_creator"("p_user_id" "uuid", "p_game_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_is_creator BOOLEAN;
BEGIN
  IF p_user_id IS NULL OR p_game_id IS NULL THEN
    RETURN false;
  END IF;
  SELECT EXISTS(
    SELECT 1 FROM public.games 
    WHERE id = p_game_id AND created_by = p_user_id
  ) INTO v_is_creator;
  RETURN COALESCE(v_is_creator, false);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."is_valid_game_id"("p_game_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (SELECT 1 FROM public.games WHERE id = p_game_id);
$$;

CREATE OR REPLACE FUNCTION "public"."is_valid_resume_id"("p_resume_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (SELECT 1 FROM public.resumes WHERE id = p_resume_id);
$$;

CREATE OR REPLACE FUNCTION "public"."join_game_by_token"("p_access_token" "text", "p_user_id" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game RECORD;
BEGIN
  SELECT id, name, access_token, created_by, created_at
  INTO v_game
  FROM games
  WHERE access_token = UPPER(p_access_token);

  IF v_game IS NULL THEN
    RETURN json_build_object('error', 'Invalid access token');
  END IF;

  INSERT INTO game_members (game_id, user_id)
  VALUES (v_game.id, p_user_id)
  ON CONFLICT (game_id, user_id) DO NOTHING;

  RETURN json_build_object(
    'id', v_game.id,
    'name', v_game.name,
    'access_token', v_game.access_token
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."reorder_round_candidates"("p_updates" "jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
BEGIN
  SELECT rc.game_id INTO v_game_id
  FROM round_candidates rc
  WHERE rc.id = ((p_updates->0)->>'id')::UUID;

  IF v_game_id IS NULL THEN
    RAISE EXCEPTION 'No matching round_candidates row';
  END IF;

  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR v_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Not authorized to reorder candidates for this game';
  END IF;

  UPDATE round_candidates rc
  SET sort_order = (u->>'sort_order')::INTEGER,
      updated_at = now()
  FROM jsonb_array_elements(p_updates) AS u
  WHERE rc.id = (u->>'id')::UUID
    AND rc.game_id = v_game_id;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."seed_round_candidates"("p_game_id" "uuid", "p_round" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_next_order INTEGER;
  v_prior_round TEXT;
  v_advance_count INTEGER;
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Not authorized to seed candidates for this game';
  END IF;

  v_prior_round := CASE p_round WHEN 'R1' THEN 'RESUME' WHEN 'R2' THEN 'R1' ELSE NULL END;

  IF v_prior_round IS NULL THEN
    -- RESUME (or any round with no prior gate): every applicant is eligible.
    SELECT COALESCE(MAX(sort_order), 0) + 1 INTO v_next_order
    FROM round_candidates WHERE game_id = p_game_id AND round = p_round;

    INSERT INTO round_candidates (game_id, application_id, round, sort_order)
    SELECT p_game_id, a.id, p_round, v_next_order + (ROW_NUMBER() OVER (ORDER BY a.submitted_at)) - 1
    FROM applications a
    WHERE a.game_id = p_game_id
      AND NOT EXISTS (
        SELECT 1 FROM round_candidates rc
        WHERE rc.game_id = p_game_id AND rc.round = p_round AND rc.application_id = a.id
      );
    RETURN;
  END IF;

  SELECT advance_count INTO v_advance_count
  FROM round_cutoffs WHERE game_id = p_game_id AND round = v_prior_round;

  -- Prune rows that no longer qualify: not within the current cutoff (or no
  -- cutoff set at all) and never actually graded in this round.
  DELETE FROM round_candidates rc
  WHERE rc.game_id = p_game_id AND rc.round = p_round
    AND NOT EXISTS (
      SELECT 1 FROM interview_scores s
      WHERE s.game_id = p_game_id AND s.round = p_round AND s.application_id = rc.application_id
    )
    AND (
      v_advance_count IS NULL
      OR rc.application_id NOT IN (
        SELECT ranked.application_id FROM (
          SELECT rc2.application_id, ROW_NUMBER() OVER (ORDER BY rc2.sort_order) AS rnk
          FROM round_candidates rc2 WHERE rc2.game_id = p_game_id AND rc2.round = v_prior_round
        ) ranked WHERE ranked.rnk <= v_advance_count
      )
    );

  IF v_advance_count IS NOT NULL THEN
    SELECT COALESCE(MAX(sort_order), 0) + 1 INTO v_next_order
    FROM round_candidates WHERE game_id = p_game_id AND round = p_round;

    INSERT INTO round_candidates (game_id, application_id, round, sort_order)
    SELECT p_game_id, ranked.application_id, p_round,
           v_next_order + (ROW_NUMBER() OVER (ORDER BY ranked.rnk)) - 1
    FROM (
      SELECT rc.application_id, ROW_NUMBER() OVER (ORDER BY rc.sort_order) AS rnk
      FROM round_candidates rc
      WHERE rc.game_id = p_game_id AND rc.round = v_prior_round
    ) ranked
    WHERE ranked.rnk <= v_advance_count
      AND NOT EXISTS (
        SELECT 1 FROM round_candidates rc2
        WHERE rc2.game_id = p_game_id AND rc2.round = p_round AND rc2.application_id = ranked.application_id
      );
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."set_round_advance_count"("p_game_id" "uuid", "p_round" "text", "p_count" integer) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR p_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Not authorized to set the advance count for this game';
  END IF;

  IF p_round NOT IN ('RESUME', 'R1', 'R2') THEN
    RAISE EXCEPTION 'Unknown round: %', p_round;
  END IF;

  INSERT INTO round_cutoffs (game_id, round, advance_count, updated_at)
  VALUES (p_game_id, p_round, p_count, now())
  ON CONFLICT (game_id, round) DO UPDATE
    SET advance_count = EXCLUDED.advance_count, updated_at = now();
END;
$$;

CREATE OR REPLACE FUNCTION "public"."set_round_candidate_color"("p_ids" "uuid"[], "p_color" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
BEGIN
  SELECT DISTINCT rc.game_id INTO v_game_id
  FROM round_candidates rc
  WHERE rc.id = ANY(p_ids);

  IF v_game_id IS NULL THEN
    RETURN;
  END IF;

  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR v_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Not authorized to color candidates for this game';
  END IF;

  UPDATE round_candidates
  SET color = p_color, updated_at = now()
  WHERE id = ANY(p_ids)
    AND game_id = v_game_id;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."set_round_candidate_notes"("p_id" "uuid", "p_notes" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
BEGIN
  SELECT rc.game_id INTO v_game_id FROM round_candidates rc WHERE rc.id = p_id;

  IF v_game_id IS NULL THEN
    RETURN;
  END IF;

  IF NOT (
    public.has_role(auth.uid(), 'admin')
    OR v_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Not authorized to add notes for this game';
  END IF;

  UPDATE round_candidates
  SET notes = NULLIF(p_notes, ''), updated_at = now()
  WHERE id = p_id AND game_id = v_game_id;
END;
$$;

CREATE OR REPLACE FUNCTION "public"."submit_application"("p_access_token" "text", "p_applicant_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_resume_id UUID;
  v_application_id UUID;
BEGIN
  -- Validate access token and get game_id
  SELECT id INTO v_game_id
  FROM games
  WHERE access_token = UPPER(p_access_token);

  IF v_game_id IS NULL THEN
    RETURN json_build_object('error', 'Invalid access token');
  END IF;

  -- Check if email already submitted for this game
  IF EXISTS (
    SELECT 1 FROM applications
    WHERE game_id = v_game_id AND applicant_email = LOWER(p_applicant_email)
  ) THEN
    RETURN json_build_object('error', 'You have already submitted an application for this period');
  END IF;

  -- Create resume record if resume_path provided
  IF p_resume_path IS NOT NULL THEN
    INSERT INTO resumes (name, pdf_path, game_id)
    VALUES (
      p_applicant_name || ' - Resume',
      p_resume_path,
      v_game_id
    )
    RETURNING id INTO v_resume_id;
  END IF;

  -- Create application record
  INSERT INTO applications (
    game_id,
    applicant_name,
    applicant_email,
    year,
    expected_graduation_year,
    gender,
    major,
    minor,
    college_of_primary_major,
    gpa,
    act_score,
    sat_score,
    military_affiliated,
    first_time_applying,
    how_did_you_hear,
    resume_id,
    profile_picture_path,
    video_youtube_url,
    video_question_2_choice,
    additional_info
  )
  VALUES (
    v_game_id,
    p_applicant_name,
    LOWER(p_applicant_email),
    p_year,
    p_expected_graduation_year,
    p_gender,
    p_major,
    p_minor,
    p_college_of_primary_major,
    p_gpa,
    p_act_score,
    p_sat_score,
    p_military_affiliated,
    p_first_time_applying,
    p_how_did_you_hear,
    v_resume_id,
    p_profile_picture_path,
    p_video_youtube_url,
    p_video_question_2_choice,
    p_additional_info
  )
  RETURNING id INTO v_application_id;

  -- Link resume to application if resume was created
  IF v_resume_id IS NOT NULL THEN
    UPDATE resumes
    SET application_id = v_application_id
    WHERE id = v_resume_id;
  END IF;

  RETURN json_build_object(
    'success', true,
    'application_id', v_application_id,
    'message', 'Application submitted successfully'
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."submit_application"("p_applicant_first_name" "text", "p_applicant_last_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text", "p_access_token" "text" DEFAULT NULL::"text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_resume_id UUID;
  v_application_id UUID;
  v_full_name TEXT;
BEGIN
  -- Combine first and last name for resume name
  v_full_name := TRIM(p_applicant_first_name || ' ' || COALESCE(p_applicant_last_name, ''));
  
  -- Get game_id: use access token if provided, otherwise use most recent game
  IF p_access_token IS NOT NULL AND p_access_token != '' THEN
    -- Use access token if provided
    SELECT id INTO v_game_id
    FROM games
    WHERE access_token = UPPER(p_access_token);

    IF v_game_id IS NULL THEN
      RETURN json_build_object('error', 'Invalid access token');
    END IF;
  ELSE
    -- Use most recent game as default
    SELECT id INTO v_game_id
    FROM games
    ORDER BY created_at DESC
    LIMIT 1;

    IF v_game_id IS NULL THEN
      RETURN json_build_object('error', 'No application period available. Please contact the administrator.');
    END IF;
  END IF;

  -- Check if email already submitted for this game
  IF EXISTS (
    SELECT 1 FROM applications
    WHERE game_id = v_game_id AND applicant_email = LOWER(p_applicant_email)
  ) THEN
    RETURN json_build_object('error', 'You have already submitted an application for this period');
  END IF;

  -- Create resume record if resume_path provided
  IF p_resume_path IS NOT NULL THEN
    INSERT INTO resumes (name, pdf_path, game_id)
    VALUES (
      v_full_name || ' - Resume',
      p_resume_path,
      v_game_id
    )
    RETURNING id INTO v_resume_id;
  END IF;

  -- Create application record
  INSERT INTO applications (
    game_id,
    first_name,
    last_name,
    applicant_name, -- Keep for backward compatibility, auto-populated
    applicant_email,
    year,
    expected_graduation_year,
    gender,
    major,
    minor,
    college_of_primary_major,
    gpa,
    act_score,
    sat_score,
    military_affiliated,
    first_time_applying,
    how_did_you_hear,
    resume_id,
    profile_picture_path,
    video_youtube_url,
    video_question_2_choice,
    additional_info
  )
  VALUES (
    v_game_id,
    p_applicant_first_name,
    COALESCE(p_applicant_last_name, ''),
    v_full_name, -- Keep applicant_name for backward compatibility
    LOWER(p_applicant_email),
    p_year,
    p_expected_graduation_year,
    p_gender,
    p_major,
    p_minor,
    p_college_of_primary_major,
    p_gpa,
    p_act_score,
    p_sat_score,
    p_military_affiliated,
    p_first_time_applying,
    p_how_did_you_hear,
    v_resume_id,
    p_profile_picture_path,
    p_video_youtube_url,
    p_video_question_2_choice,
    p_additional_info
  )
  RETURNING id INTO v_application_id;

  -- Link resume to application if resume was created
  IF v_resume_id IS NOT NULL THEN
    UPDATE resumes
    SET application_id = v_application_id
    WHERE id = v_resume_id;
  END IF;

  RETURN json_build_object(
    'success', true,
    'application_id', v_application_id,
    'message', 'Application submitted successfully'
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."submit_comparison"("p_user_id" "uuid", "p_game_id" "uuid", "p_resume_a" "uuid", "p_resume_b" "uuid", "p_winner" "uuid") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_pair_hash TEXT;
  v_rating_a DOUBLE PRECISION;
  v_rating_b DOUBLE PRECISION;
  v_expected_a DOUBLE PRECISION;
  v_expected_b DOUBLE PRECISION;
  v_score_a DOUBLE PRECISION;
  v_score_b DOUBLE PRECISION;
  v_new_rating_a DOUBLE PRECISION;
  v_new_rating_b DOUBLE PRECISION;
  v_k DOUBLE PRECISION := 24;
  v_total_comparisons INTEGER;
BEGIN
  IF p_winner NOT IN (p_resume_a, p_resume_b) THEN
    RETURN json_build_object('error', 'Winner must be one of the two resumes');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM resumes 
    WHERE id = p_resume_a AND game_id = p_game_id
  ) OR NOT EXISTS (
    SELECT 1 FROM resumes 
    WHERE id = p_resume_b AND game_id = p_game_id
  ) THEN
    RETURN json_build_object('error', 'Resumes do not belong to this game');
  END IF;

  IF p_resume_a < p_resume_b THEN
    v_pair_hash := p_resume_a::text || ':' || p_resume_b::text;
  ELSE
    v_pair_hash := p_resume_b::text || ':' || p_resume_a::text;
  END IF;

  INSERT INTO comparisons (user_id, game_id, resume_a_id, resume_b_id, winner_id, pair_hash)
  VALUES (p_user_id, p_game_id, p_resume_a, p_resume_b, p_winner, v_pair_hash);

  SELECT rating INTO v_rating_a FROM elo_ratings WHERE resume_id = p_resume_a;
  SELECT rating INTO v_rating_b FROM elo_ratings WHERE resume_id = p_resume_b;

  v_expected_a := 1.0 / (1.0 + power(10.0, (v_rating_b - v_rating_a) / 400.0));
  v_expected_b := 1.0 - v_expected_a;

  IF p_winner = p_resume_a THEN
    v_score_a := 1.0;
    v_score_b := 0.0;
  ELSE
    v_score_a := 0.0;
    v_score_b := 1.0;
  END IF;

  v_new_rating_a := v_rating_a + v_k * (v_score_a - v_expected_a);
  v_new_rating_b := v_rating_b + v_k * (v_score_b - v_expected_b);

  UPDATE elo_ratings
  SET rating = v_new_rating_a, games = games + 1, updated_at = now()
  WHERE resume_id = p_resume_a;

  UPDATE elo_ratings
  SET rating = v_new_rating_b, games = games + 1, updated_at = now()
  WHERE resume_id = p_resume_b;

  SELECT COUNT(*) INTO v_total_comparisons
  FROM comparisons 
  WHERE user_id = p_user_id AND game_id = p_game_id;

  RETURN json_build_object(
    'success', true,
    'totalComparisons', v_total_comparisons
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."submit_interview_score"("p_application_id" "uuid", "p_interviewer_id" "uuid", "p_round" "text", "p_co_interviewer_name" "text", "p_room_label" "text", "p_section_scores" "jsonb", "p_section_totals" "jsonb", "p_total_score" numeric, "p_recommendation" "text", "p_overall_impression" "text", "p_availability" "jsonb", "p_candidate_phone" "text", "p_presentation_path" "text", "p_glaring_concerns" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_id UUID;
BEGIN
  SELECT game_id INTO v_game_id FROM applications WHERE id = p_application_id;
  IF v_game_id IS NULL THEN
    RETURN json_build_object('error', 'Application not found');
  END IF;

  IF NOT (
    p_interviewer_id = auth.uid()
    AND (
      v_game_id IN (SELECT game_id FROM game_members WHERE user_id = auth.uid())
      OR v_game_id IN (SELECT id FROM games WHERE created_by = auth.uid())
      OR public.has_role(auth.uid(), 'admin')
    )
  ) THEN
    RETURN json_build_object('error', 'Not authorized to submit a score for this candidate');
  END IF;

  INSERT INTO interview_scores (
    game_id, application_id, interviewer_id, co_interviewer_name, round, room_label,
    section_scores, section_totals, total_score, recommendation, overall_impression,
    availability, candidate_phone, presentation_path, glaring_concerns
  )
  VALUES (
    v_game_id, p_application_id, p_interviewer_id, p_co_interviewer_name, p_round, p_room_label,
    p_section_scores, p_section_totals, p_total_score, p_recommendation, p_overall_impression,
    p_availability, p_candidate_phone, p_presentation_path, p_glaring_concerns
  )
  ON CONFLICT (round, application_id, interviewer_id)
  DO UPDATE SET
    co_interviewer_name = EXCLUDED.co_interviewer_name,
    room_label = EXCLUDED.room_label,
    section_scores = EXCLUDED.section_scores,
    section_totals = EXCLUDED.section_totals,
    total_score = EXCLUDED.total_score,
    recommendation = EXCLUDED.recommendation,
    overall_impression = EXCLUDED.overall_impression,
    availability = EXCLUDED.availability,
    candidate_phone = EXCLUDED.candidate_phone,
    presentation_path = EXCLUDED.presentation_path,
    glaring_concerns = EXCLUDED.glaring_concerns,
    submitted_at = now()
  RETURNING id INTO v_id;

  -- Make sure this application has a round_candidates row so it shows up
  -- in deliberation as soon as the first score comes in.
  INSERT INTO round_candidates (game_id, application_id, round, sort_order)
  VALUES (v_game_id, p_application_id, p_round, 0)
  ON CONFLICT (game_id, round, application_id) DO NOTHING;

  RETURN json_build_object('success', true, 'id', v_id);
END;
$$;

CREATE OR REPLACE FUNCTION "public"."submit_video_grade"("p_application_id" "uuid", "p_grader_id" "uuid", "p_question_1_score" integer, "p_question_2_choice" "text", "p_question_2_score" integer, "p_notes" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game_id UUID;
  v_grade_id UUID;
BEGIN
  -- Get game_id from application
  SELECT game_id INTO v_game_id
  FROM applications
  WHERE id = p_application_id;

  IF v_game_id IS NULL THEN
    RETURN json_build_object('error', 'Application not found');
  END IF;

  -- Validate scores
  IF p_question_1_score < 1 OR p_question_1_score > 5 THEN
    RETURN json_build_object('error', 'Question 1 score must be between 1 and 5');
  END IF;

  IF p_question_2_score < 1 OR p_question_2_score > 5 THEN
    RETURN json_build_object('error', 'Question 2 score must be between 1 and 5');
  END IF;

  -- Insert or update grade (UPSERT)
  INSERT INTO video_grades (
    application_id,
    grader_id,
    game_id,
    question_1_score,
    question_2_choice,
    question_2_score,
    notes
  )
  VALUES (
    p_application_id,
    p_grader_id,
    v_game_id,
    p_question_1_score,
    p_question_2_choice,
    p_question_2_score,
    p_notes
  )
  ON CONFLICT (application_id, grader_id)
  DO UPDATE SET
    question_1_score = EXCLUDED.question_1_score,
    question_2_choice = EXCLUDED.question_2_choice,
    question_2_score = EXCLUDED.question_2_score,
    notes = EXCLUDED.notes,
    graded_at = now()
  RETURNING id INTO v_grade_id;

  RETURN json_build_object(
    'success', true,
    'grade_id', v_grade_id,
    'total_score', p_question_1_score + p_question_2_score
  );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."validate_access_token"("p_access_token" "text") RETURNS json
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_game RECORD;
BEGIN
  -- Find game by access token
  SELECT id, name, access_token, created_by, created_at
  INTO v_game
  FROM games
  WHERE access_token = UPPER(p_access_token);

  IF v_game IS NULL THEN
    RETURN json_build_object('error', 'Invalid access token');
  END IF;

  RETURN json_build_object(
    'valid', true,
    'id', v_game.id,
    'name', v_game.name,
    'access_token', v_game.access_token
  );
END;
$$;


DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', r.policyname, r.schemaname, r.tablename);
  END LOOP;
END $$;

CREATE POLICY "Admins and game creators can read round candidates" ON "public"."round_candidates" FOR SELECT USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins and game creators can read round cutoffs" ON "public"."round_cutoffs" FOR SELECT USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins and game creators can update applications" ON "public"."applications" FOR UPDATE USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins and game creators can update round candidates" ON "public"."round_candidates" FOR UPDATE USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins and game creators can upsert round candidates" ON "public"."round_candidates" FOR INSERT WITH CHECK ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins and users can create games" ON "public"."games" FOR INSERT WITH CHECK ((("created_by" = "auth"."uid"()) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Admins can read all profiles" ON "public"."profiles" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));

CREATE POLICY "Admins can read all ratings" ON "public"."elo_ratings" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));

CREATE POLICY "Anyone can read games" ON "public"."games" FOR SELECT USING (true);

CREATE POLICY "Anyone can submit applications" ON "public"."applications" FOR INSERT WITH CHECK (true);

CREATE POLICY "Authenticated users can insert their own grades" ON "public"."video_grades" FOR INSERT WITH CHECK ((("grader_id" = "auth"."uid"()) AND (("game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
   FROM "public"."comparisons"
  WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));

CREATE POLICY "Authenticated users can read active resumes in their games" ON "public"."resumes" FOR SELECT TO "authenticated" USING ((("game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
   FROM "public"."comparisons"
  WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "game_members"."game_id"
   FROM "public"."game_members"
  WHERE ("game_members"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Authenticated users can read applications in their games" ON "public"."applications" FOR SELECT TO "authenticated" USING ((("game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
   FROM "public"."comparisons"
  WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "game_members"."game_id"
   FROM "public"."game_members"
  WHERE ("game_members"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Game creators can delete resumes" ON "public"."resumes" FOR DELETE USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Game creators can update resumes" ON "public"."resumes" FOR UPDATE USING ((("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Game creators can update their games" ON "public"."games" FOR UPDATE USING ((("created_by" = "auth"."uid"()) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Interviewers can update their own scores" ON "public"."interview_scores" FOR UPDATE USING (("interviewer_id" = "auth"."uid"())) WITH CHECK (("interviewer_id" = "auth"."uid"()));

CREATE POLICY "Members can insert their own interview scores" ON "public"."interview_scores" FOR INSERT WITH CHECK ((("interviewer_id" = "auth"."uid"()) AND (("game_id" IN ( SELECT "game_members"."game_id"
   FROM "public"."game_members"
  WHERE ("game_members"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));

CREATE POLICY "Members can read interview scores in their games" ON "public"."interview_scores" FOR SELECT USING ((("game_id" IN ( SELECT "game_members"."game_id"
   FROM "public"."game_members"
  WHERE ("game_members"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Members can read their own membership rows" ON "public"."game_members" FOR SELECT USING ((("user_id" = "auth"."uid"()) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Users can add themselves as members" ON "public"."game_members" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));

CREATE POLICY "Users can insert comparisons in their games" ON "public"."comparisons" FOR INSERT WITH CHECK ((("auth"."uid"() = "user_id") AND (("game_id" IN ( SELECT DISTINCT "comparisons_1"."game_id"
   FROM "public"."comparisons" "comparisons_1"
  WHERE ("comparisons_1"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR (EXISTS ( SELECT 1
   FROM "public"."resumes" "r"
  WHERE ("r"."game_id" = "comparisons"."game_id")
 LIMIT 1)))));

CREATE POLICY "Users can insert own profile" ON "public"."profiles" FOR INSERT WITH CHECK (("auth"."uid"() = "id"));

CREATE POLICY "Users can read comparisons in their games" ON "public"."comparisons" FOR SELECT USING ((("user_id" = "auth"."uid"()) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Users can read grades in their games" ON "public"."video_grades" FOR SELECT USING ((("grader_id" = "auth"."uid"()) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));

CREATE POLICY "Users can read own profile" ON "public"."profiles" FOR SELECT USING (("auth"."uid"() = "id"));

CREATE POLICY "Users can read ratings in their games" ON "public"."elo_ratings" FOR SELECT TO "authenticated" USING (("resume_id" IN ( SELECT "resumes"."id"
   FROM "public"."resumes"
  WHERE (("resumes"."game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
           FROM "public"."comparisons"
          WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("resumes"."game_id" IN ( SELECT "games"."id"
           FROM "public"."games"
          WHERE ("games"."created_by" = "auth"."uid"())))))));

CREATE POLICY "Users can read resumes in their games" ON "public"."resumes" FOR SELECT TO "authenticated" USING ((("active" = true) AND (("game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
   FROM "public"."comparisons"
  WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));

CREATE POLICY "Users can update own profile" ON "public"."profiles" FOR UPDATE USING (("auth"."uid"() = "id"));

CREATE POLICY "Users can update their own grades" ON "public"."video_grades" FOR UPDATE USING ((("grader_id" = "auth"."uid"()) AND (("game_id" IN ( SELECT DISTINCT "comparisons"."game_id"
   FROM "public"."comparisons"
  WHERE ("comparisons"."user_id" = "auth"."uid"()))) OR ("game_id" IN ( SELECT "games"."id"
   FROM "public"."games"
  WHERE ("games"."created_by" = "auth"."uid"()))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));

CREATE POLICY "elo_ratings_insert_all_cases" ON "public"."elo_ratings" FOR INSERT WITH CHECK (("public"."check_resume_exists"("resume_id") OR (("auth"."uid"() IS NOT NULL) AND "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));

CREATE POLICY "resumes_insert_all_cases" ON "public"."resumes" FOR INSERT WITH CHECK (((("auth"."uid"() IS NULL) AND "public"."check_game_exists"("game_id")) OR (("auth"."uid"() IS NOT NULL) AND "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) OR (("auth"."uid"() IS NOT NULL) AND "public"."is_game_creator"("auth"."uid"(), "game_id"))));


REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM anon, authenticated;

GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";



GRANT ALL ON FUNCTION "public"."assign_candidate_number"() TO "anon";
GRANT ALL ON FUNCTION "public"."assign_candidate_number"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_candidate_number"() TO "service_role";



GRANT ALL ON FUNCTION "public"."check_game_exists"("p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."check_game_exists"("p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."check_game_exists"("p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."check_resume_exists"("p_resume_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."check_resume_exists"("p_resume_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."check_resume_exists"("p_resume_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_game"("p_name" "text", "p_created_by" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."create_game"("p_name" "text", "p_created_by" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_game"("p_name" "text", "p_created_by" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."generate_access_token"() TO "anon";
GRANT ALL ON FUNCTION "public"."generate_access_token"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."generate_access_token"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_application_details"("p_application_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_application_details"("p_application_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_application_details"("p_application_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_application_interview_scores"("p_application_id" "uuid", "p_round" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_application_interview_scores"("p_application_id" "uuid", "p_round" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_application_interview_scores"("p_application_id" "uuid", "p_round" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_applications_for_grading"("p_game_id" "uuid", "p_grader_id" "uuid", "p_graded_only" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."get_applications_for_grading"("p_game_id" "uuid", "p_grader_id" "uuid", "p_graded_only" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_applications_for_grading"("p_game_id" "uuid", "p_grader_id" "uuid", "p_graded_only" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_combined_rankings"("p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_combined_rankings"("p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_combined_rankings"("p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_default_application_game"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_default_application_game"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_default_application_game"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_interview_roster"("p_game_id" "uuid", "p_round" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_interview_roster"("p_game_id" "uuid", "p_round" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_interview_roster"("p_game_id" "uuid", "p_round" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_next_pair"("p_user_id" "uuid", "p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_next_pair"("p_user_id" "uuid", "p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_next_pair"("p_user_id" "uuid", "p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_resume_deliberation"("p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_resume_deliberation"("p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_resume_deliberation"("p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_round_cutoffs"("p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_round_cutoffs"("p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_round_cutoffs"("p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_round_deliberation"("p_game_id" "uuid", "p_round" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_round_deliberation"("p_game_id" "uuid", "p_round" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_round_deliberation"("p_game_id" "uuid", "p_round" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_user_comparison_count"("p_user_id" "uuid", "p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_user_comparison_count"("p_user_id" "uuid", "p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_user_comparison_count"("p_user_id" "uuid", "p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_resume"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_resume"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_resume"() TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "anon";
GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "authenticated";
GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_game_creator"("p_user_id" "uuid", "p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_game_creator"("p_user_id" "uuid", "p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_game_creator"("p_user_id" "uuid", "p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_valid_game_id"("p_game_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_valid_game_id"("p_game_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_valid_game_id"("p_game_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_valid_resume_id"("p_resume_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_valid_resume_id"("p_resume_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_valid_resume_id"("p_resume_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."join_game_by_token"("p_access_token" "text", "p_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."join_game_by_token"("p_access_token" "text", "p_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."join_game_by_token"("p_access_token" "text", "p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."reorder_round_candidates"("p_updates" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."reorder_round_candidates"("p_updates" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."reorder_round_candidates"("p_updates" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."seed_round_candidates"("p_game_id" "uuid", "p_round" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."seed_round_candidates"("p_game_id" "uuid", "p_round" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."seed_round_candidates"("p_game_id" "uuid", "p_round" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_round_advance_count"("p_game_id" "uuid", "p_round" "text", "p_count" integer) TO "anon";
GRANT ALL ON FUNCTION "public"."set_round_advance_count"("p_game_id" "uuid", "p_round" "text", "p_count" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_round_advance_count"("p_game_id" "uuid", "p_round" "text", "p_count" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."set_round_candidate_color"("p_ids" "uuid"[], "p_color" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."set_round_candidate_color"("p_ids" "uuid"[], "p_color" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_round_candidate_color"("p_ids" "uuid"[], "p_color" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_round_candidate_notes"("p_id" "uuid", "p_notes" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."set_round_candidate_notes"("p_id" "uuid", "p_notes" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_round_candidate_notes"("p_id" "uuid", "p_notes" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."submit_application"("p_access_token" "text", "p_applicant_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."submit_application"("p_access_token" "text", "p_applicant_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_application"("p_access_token" "text", "p_applicant_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."submit_application"("p_applicant_first_name" "text", "p_applicant_last_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text", "p_access_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."submit_application"("p_applicant_first_name" "text", "p_applicant_last_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text", "p_access_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_application"("p_applicant_first_name" "text", "p_applicant_last_name" "text", "p_applicant_email" "text", "p_year" "text", "p_expected_graduation_year" "text", "p_gender" "text", "p_major" "text", "p_minor" "text", "p_college_of_primary_major" "text", "p_gpa" "text", "p_act_score" "text", "p_sat_score" "text", "p_military_affiliated" "text", "p_first_time_applying" "text", "p_how_did_you_hear" "text", "p_resume_path" "text", "p_profile_picture_path" "text", "p_video_youtube_url" "text", "p_video_question_2_choice" "text", "p_additional_info" "text", "p_access_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."submit_comparison"("p_user_id" "uuid", "p_game_id" "uuid", "p_resume_a" "uuid", "p_resume_b" "uuid", "p_winner" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."submit_comparison"("p_user_id" "uuid", "p_game_id" "uuid", "p_resume_a" "uuid", "p_resume_b" "uuid", "p_winner" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_comparison"("p_user_id" "uuid", "p_game_id" "uuid", "p_resume_a" "uuid", "p_resume_b" "uuid", "p_winner" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."submit_interview_score"("p_application_id" "uuid", "p_interviewer_id" "uuid", "p_round" "text", "p_co_interviewer_name" "text", "p_room_label" "text", "p_section_scores" "jsonb", "p_section_totals" "jsonb", "p_total_score" numeric, "p_recommendation" "text", "p_overall_impression" "text", "p_availability" "jsonb", "p_candidate_phone" "text", "p_presentation_path" "text", "p_glaring_concerns" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."submit_interview_score"("p_application_id" "uuid", "p_interviewer_id" "uuid", "p_round" "text", "p_co_interviewer_name" "text", "p_room_label" "text", "p_section_scores" "jsonb", "p_section_totals" "jsonb", "p_total_score" numeric, "p_recommendation" "text", "p_overall_impression" "text", "p_availability" "jsonb", "p_candidate_phone" "text", "p_presentation_path" "text", "p_glaring_concerns" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_interview_score"("p_application_id" "uuid", "p_interviewer_id" "uuid", "p_round" "text", "p_co_interviewer_name" "text", "p_room_label" "text", "p_section_scores" "jsonb", "p_section_totals" "jsonb", "p_total_score" numeric, "p_recommendation" "text", "p_overall_impression" "text", "p_availability" "jsonb", "p_candidate_phone" "text", "p_presentation_path" "text", "p_glaring_concerns" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."submit_video_grade"("p_application_id" "uuid", "p_grader_id" "uuid", "p_question_1_score" integer, "p_question_2_choice" "text", "p_question_2_score" integer, "p_notes" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."submit_video_grade"("p_application_id" "uuid", "p_grader_id" "uuid", "p_question_1_score" integer, "p_question_2_choice" "text", "p_question_2_score" integer, "p_notes" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_video_grade"("p_application_id" "uuid", "p_grader_id" "uuid", "p_question_1_score" integer, "p_question_2_choice" "text", "p_question_2_score" integer, "p_notes" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."validate_access_token"("p_access_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."validate_access_token"("p_access_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."validate_access_token"("p_access_token" "text") TO "service_role";



GRANT ALL ON TABLE "public"."applications" TO "anon";
GRANT ALL ON TABLE "public"."applications" TO "authenticated";
GRANT ALL ON TABLE "public"."applications" TO "service_role";



GRANT ALL ON TABLE "public"."comparisons" TO "anon";
GRANT ALL ON TABLE "public"."comparisons" TO "authenticated";
GRANT ALL ON TABLE "public"."comparisons" TO "service_role";



-- Production is Postgres 17 and records MAINTAIN on these grants. Local
-- Supabase here is Postgres 15, which has no MAINTAIN privilege. GRANT ALL
-- plus REVOKE UPDATE matches production on both versions: anon and
-- authenticated can read and insert ratings, and cannot update them.
GRANT ALL ON TABLE "public"."elo_ratings" TO "anon";
GRANT ALL ON TABLE "public"."elo_ratings" TO "authenticated";
REVOKE UPDATE ON TABLE "public"."elo_ratings" FROM "anon";
REVOKE UPDATE ON TABLE "public"."elo_ratings" FROM "authenticated";
GRANT ALL ON TABLE "public"."elo_ratings" TO "service_role";



GRANT ALL ON TABLE "public"."game_members" TO "anon";
GRANT ALL ON TABLE "public"."game_members" TO "authenticated";
GRANT ALL ON TABLE "public"."game_members" TO "service_role";



GRANT ALL ON TABLE "public"."games" TO "anon";
GRANT ALL ON TABLE "public"."games" TO "authenticated";
GRANT ALL ON TABLE "public"."games" TO "service_role";



GRANT ALL ON TABLE "public"."interview_scores" TO "anon";
GRANT ALL ON TABLE "public"."interview_scores" TO "authenticated";
GRANT ALL ON TABLE "public"."interview_scores" TO "service_role";



GRANT ALL ON TABLE "public"."profiles" TO "anon";
GRANT ALL ON TABLE "public"."profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."profiles" TO "service_role";



GRANT ALL ON TABLE "public"."resumes" TO "anon";
GRANT ALL ON TABLE "public"."resumes" TO "authenticated";
GRANT ALL ON TABLE "public"."resumes" TO "service_role";



GRANT ALL ON TABLE "public"."round_candidates" TO "anon";
GRANT ALL ON TABLE "public"."round_candidates" TO "authenticated";
GRANT ALL ON TABLE "public"."round_candidates" TO "service_role";



GRANT ALL ON TABLE "public"."round_cutoffs" TO "anon";
GRANT ALL ON TABLE "public"."round_cutoffs" TO "authenticated";
GRANT ALL ON TABLE "public"."round_cutoffs" TO "service_role";



GRANT ALL ON TABLE "public"."video_grades" TO "anon";
GRANT ALL ON TABLE "public"."video_grades" TO "authenticated";
GRANT ALL ON TABLE "public"."video_grades" TO "service_role";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";
