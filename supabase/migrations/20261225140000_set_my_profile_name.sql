-- Lets a signed-in user set their own display name without needing an UPDATE
-- policy on profiles (which would also expose the role column).
CREATE OR REPLACE FUNCTION public.set_my_profile_name(p_first_name text, p_last_name text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_first text := nullif(btrim(p_first_name), '');
  v_last text := nullif(btrim(p_last_name), '');
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;
  IF v_first IS NULL OR v_last IS NULL THEN
    RAISE EXCEPTION 'First and last name are required' USING ERRCODE = '22023';
  END IF;
  IF length(v_first) > 100 OR length(v_last) > 100 THEN
    RAISE EXCEPTION 'Name is too long' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.profiles (id, first_name, last_name)
  VALUES (v_uid, v_first, v_last)
  ON CONFLICT (id) DO UPDATE
    SET first_name = EXCLUDED.first_name,
        last_name = EXCLUDED.last_name;
END;
$$;

REVOKE ALL ON FUNCTION public.set_my_profile_name(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_my_profile_name(text, text) TO authenticated;
