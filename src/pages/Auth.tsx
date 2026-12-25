import { useState, useEffect, useMemo } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import type { User } from '@supabase/supabase-js';
import { useAuth } from '@/hooks/useAuth';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { InputOTP, InputOTPGroup, InputOTPSlot } from '@/components/ui/input-otp';
import { ArrowLeft, KeyRound, Loader2, Mail } from 'lucide-react';
import { z } from 'zod';
import { toast } from 'sonner';

const emailSchema = z.string().trim().email('Enter a valid email address');

const passwordSchema = z.object({
  email: emailSchema,
  password: z.string().min(6, 'Password must be at least 6 characters'),
});

const signupSchema = passwordSchema.extend({
  firstName: z.string().trim().min(1, 'First name is required'),
  lastName: z.string().trim().min(1, 'Last name is required'),
});

const nameSchema = z.object({
  firstName: z.string().trim().min(1, 'First name is required'),
  lastName: z.string().trim().min(1, 'Last name is required'),
});

const CODE_LENGTH = 6;
const RESEND_COOLDOWN_SECONDS = 60;
const DEFAULT_NEXT = '/select-game';

type Step = 'start' | 'code' | 'password' | 'name';

// Only same-origin paths, so ?next= can't be used as an open redirect.
function safeNext(raw: string | null): string {
  if (!raw || !raw.startsWith('/') || raw.startsWith('//') || raw.startsWith('/auth')) return DEFAULT_NEXT;
  return raw;
}

function namesFromMetadata(user: User | null) {
  const meta = (user?.user_metadata ?? {}) as Record<string, string | undefined>;
  if (meta.first_name || meta.given_name) {
    return {
      firstName: meta.first_name ?? meta.given_name ?? '',
      lastName: meta.last_name ?? meta.family_name ?? '',
    };
  }
  const full = (meta.full_name ?? meta.name ?? '').trim();
  const [first = '', ...rest] = full.split(/\s+/);
  return { firstName: first, lastName: rest.join(' ') };
}

function friendlyAuthError(error: Error & { code?: string; status?: number }): string {
  const message = error.message ?? '';
  if (error.code === 'over_email_send_rate_limit' || error.status === 429) {
    return 'Too many emails were requested. Wait a minute and try again, or use another sign-in option.';
  }
  if (message.includes('Invalid login credentials')) return 'Invalid email or password';
  if (error.code === 'otp_expired' || /token has expired or is invalid|link is invalid or has expired/i.test(message)) {
    return 'That code is invalid or has expired. Request a new one.';
  }
  if (/provider is not enabled/i.test(message)) return 'Google sign-in is not set up yet. Use email instead.';
  return message || 'Something went wrong. Please try again.';
}

function GoogleIcon() {
  return (
    <svg viewBox="0 0 24 24" className="mr-2 h-4 w-4" aria-hidden="true">
      <path fill="#4285F4" d="M23.52 12.27c0-.85-.08-1.67-.22-2.45H12v4.64h6.47a5.53 5.53 0 0 1-2.4 3.63v3.01h3.88c2.27-2.09 3.57-5.17 3.57-8.83z" />
      <path fill="#34A853" d="M12 24c3.24 0 5.96-1.07 7.95-2.9l-3.88-3.01c-1.08.72-2.45 1.15-4.07 1.15-3.13 0-5.78-2.11-6.73-4.96H1.26v3.11A12 12 0 0 0 12 24z" />
      <path fill="#FBBC05" d="M5.27 14.28A7.2 7.2 0 0 1 4.89 12c0-.79.14-1.56.38-2.28V6.61H1.26A12 12 0 0 0 0 12c0 1.94.46 3.77 1.26 5.39l4.01-3.11z" />
      <path fill="#EA4335" d="M12 4.75c1.77 0 3.35.61 4.6 1.8l3.44-3.44A11.97 11.97 0 0 0 12 0 12 12 0 0 0 1.26 6.61l4.01 3.11C6.22 6.86 8.87 4.75 12 4.75z" />
    </svg>
  );
}

export default function Auth() {
  const [step, setStep] = useState<Step>('start');
  const [email, setEmail] = useState('');
  const [code, setCode] = useState('');
  const [password, setPassword] = useState('');
  const [firstName, setFirstName] = useState('');
  const [lastName, setLastName] = useState('');
  const [passwordMode, setPasswordMode] = useState<'signin' | 'signup'>('signin');
  const [isLoading, setIsLoading] = useState(false);
  const [googleEnabled, setGoogleEnabled] = useState(false);
  const [resendIn, setResendIn] = useState(0);
  const {
    user, profileName, profileLoaded,
    signIn, signUp, signInWithGoogle, sendEmailCode, verifyEmailCode, updateProfileName,
  } = useAuth();
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const next = safeNext(searchParams.get('next'));

  const redirectTo = useMemo(() => {
    const url = new URL('/auth', window.location.origin);
    if (next !== DEFAULT_NEXT) url.searchParams.set('next', next);
    return url.toString();
  }, [next]);

  const needsName = !!user && profileLoaded && !profileName?.firstName?.trim();

  // Show Google only when the Supabase project reports the provider as enabled,
  // so the button never appears before the OAuth client is configured.
  useEffect(() => {
    const url = import.meta.env.VITE_SUPABASE_URL;
    const key = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY;
    if (!url || !key) return;
    const controller = new AbortController();
    fetch(`${url}/auth/v1/settings`, { headers: { apikey: key }, signal: controller.signal })
      .then((res) => (res.ok ? res.json() : null))
      .then((settings) => setGoogleEnabled(!!settings?.external?.google))
      .catch(() => setGoogleEnabled(false));
    return () => controller.abort();
  }, []);

  // Supabase reports failed email links and OAuth callbacks in the URL hash or query.
  useEffect(() => {
    const hash = new URLSearchParams(window.location.hash.replace(/^#/, ''));
    const description = hash.get('error_description') ?? searchParams.get('error_description');
    if (description) {
      const code = hash.get('error_code') ?? searchParams.get('error_code') ?? undefined;
      toast.error(friendlyAuthError(Object.assign(new Error(description.replace(/\+/g, ' ')), { code })));
      window.history.replaceState(null, '', window.location.pathname + (next !== DEFAULT_NEXT ? `?next=${encodeURIComponent(next)}` : ''));
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    if (!user || !profileLoaded) return;
    if (needsName) {
      if (step !== 'name') {
        const fromMeta = namesFromMetadata(user);
        setFirstName(fromMeta.firstName);
        setLastName(fromMeta.lastName);
        setStep('name');
      }
      return;
    }
    navigate(next, { replace: true });
  }, [user, profileLoaded, needsName, next, navigate, step]);

  useEffect(() => {
    if (resendIn <= 0) return;
    const timer = setTimeout(() => setResendIn((s) => s - 1), 1000);
    return () => clearTimeout(timer);
  }, [resendIn]);

  const handleGoogle = async () => {
    setIsLoading(true);
    const { error } = await signInWithGoogle(redirectTo);
    if (error) {
      toast.error(friendlyAuthError(error));
      setIsLoading(false);
    }
  };

  const handleSendCode = async (e?: React.FormEvent) => {
    e?.preventDefault();
    const parsed = emailSchema.safeParse(email);
    if (!parsed.success) {
      toast.error(parsed.error.errors[0].message);
      return;
    }
    setIsLoading(true);
    try {
      const { error } = await sendEmailCode(parsed.data, redirectTo);
      if (error) {
        toast.error(friendlyAuthError(error));
        return;
      }
      setEmail(parsed.data);
      setCode('');
      setResendIn(RESEND_COOLDOWN_SECONDS);
      setStep('code');
    } finally {
      setIsLoading(false);
    }
  };

  const handleVerifyCode = async (value = code) => {
    if (value.length !== CODE_LENGTH) return;
    setIsLoading(true);
    try {
      const { error } = await verifyEmailCode(email, value);
      if (error) {
        toast.error(friendlyAuthError(error));
        setCode('');
      }
    } finally {
      setIsLoading(false);
    }
  };

  const handlePassword = async (e: React.FormEvent) => {
    e.preventDefault();
    const validation = passwordMode === 'signin'
      ? passwordSchema.safeParse({ email, password })
      : signupSchema.safeParse({ email, password, firstName, lastName });
    if (!validation.success) {
      toast.error(validation.error.errors[0].message);
      return;
    }

    setIsLoading(true);
    try {
      if (passwordMode === 'signin') {
        const { error } = await signIn(email.trim(), password);
        if (error) toast.error(friendlyAuthError(error));
      } else {
        const { error } = await signUp(email.trim(), password, firstName.trim(), lastName.trim());
        if (error) {
          toast.error(
            error.message.includes('already registered')
              ? 'This email is already registered. Sign in instead.'
              : friendlyAuthError(error),
          );
        } else {
          toast.success('Account created! You can now sign in.');
          setPasswordMode('signin');
          setPassword('');
        }
      }
    } finally {
      setIsLoading(false);
    }
  };

  const handleSaveName = async (e: React.FormEvent) => {
    e.preventDefault();
    const parsed = nameSchema.safeParse({ firstName, lastName });
    if (!parsed.success) {
      toast.error(parsed.error.errors[0].message);
      return;
    }
    setIsLoading(true);
    try {
      const { error } = await updateProfileName(parsed.data.firstName, parsed.data.lastName);
      if (error) toast.error(error.message);
    } finally {
      setIsLoading(false);
    }
  };

  const backToStart = () => {
    setStep('start');
    setCode('');
    setPassword('');
  };

  const header = {
    start: { title: 'Sign in', description: 'For reviewers, interviewers and admins. New here? The same steps create your account.' },
    code: { title: 'Check your email', description: `We sent a sign-in link and a ${CODE_LENGTH}-digit code to ${email}.` },
    password: { title: passwordMode === 'signin' ? 'Sign in with password' : 'Create an account', description: 'Accounts made with a password keep working.' },
    name: { title: 'One last step', description: 'Tell us your name so other reviewers know who scored what.' },
  }[step];

  if (user && !profileLoaded) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-background">
        <Loader2 className="h-8 w-8 animate-spin text-muted-foreground" />
      </div>
    );
  }

  return (
    <div className="min-h-screen flex items-center justify-center bg-background p-4">
      <div className="w-full max-w-md animate-fade-in">
        <div className="text-center mb-8">
          <div className="inline-flex items-center justify-center mb-4">
            <img src="/bucc-logo.png" alt="BUCC logo" className="w-16 h-16 object-contain" />
          </div>
          <h1 className="text-3xl font-bold text-foreground">BUCC Recruitment</h1>
          <p className="text-muted-foreground mt-2">Review applications, grade videos and run interviews</p>
        </div>

        <Card className="glass-panel">
          <CardHeader className="pb-4">
            <CardTitle className="text-xl">{header.title}</CardTitle>
            <CardDescription>{header.description}</CardDescription>
          </CardHeader>
          <CardContent className="space-y-4">
            {step === 'start' && (
              <>
                {googleEnabled && (
                  <>
                    <Button type="button" variant="outline" className="w-full" onClick={handleGoogle} disabled={isLoading}>
                      <GoogleIcon />
                      Continue with Google
                    </Button>
                    <div className="relative">
                      <div className="absolute inset-0 flex items-center"><span className="w-full border-t" /></div>
                      <div className="relative flex justify-center text-xs uppercase">
                        <span className="bg-card px-2 text-muted-foreground">or</span>
                      </div>
                    </div>
                  </>
                )}
                <form onSubmit={handleSendCode} className="space-y-4">
                  <div className="space-y-2">
                    <Label htmlFor="email">Email</Label>
                    <Input
                      id="email"
                      type="email"
                      autoComplete="email"
                      placeholder="you@example.com"
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      required
                      disabled={isLoading}
                    />
                  </div>
                  <Button type="submit" className="w-full" disabled={isLoading}>
                    {isLoading ? <Loader2 className="mr-2 h-4 w-4 animate-spin" /> : <Mail className="mr-2 h-4 w-4" />}
                    Email me a sign-in code
                  </Button>
                </form>
                <Button type="button" variant="link" className="w-full text-muted-foreground" onClick={() => setStep('password')}>
                  <KeyRound className="mr-2 h-4 w-4" />
                  Use a password instead
                </Button>
              </>
            )}

            {step === 'code' && (
              <>
                <div className="flex flex-col items-center gap-3">
                  <Label htmlFor="otp" className="sr-only">Sign-in code</Label>
                  <InputOTP
                    id="otp"
                    maxLength={CODE_LENGTH}
                    value={code}
                    onChange={setCode}
                    onComplete={(value: string) => handleVerifyCode(value)}
                    disabled={isLoading}
                    autoFocus
                    inputMode="numeric"
                    autoComplete="one-time-code"
                  >
                    <InputOTPGroup>
                      {Array.from({ length: CODE_LENGTH }, (_, i) => <InputOTPSlot key={i} index={i} />)}
                    </InputOTPGroup>
                  </InputOTP>
                  <p className="text-sm text-muted-foreground text-center">
                    Enter the code, or open the link in the email on this device.
                  </p>
                </div>
                <Button className="w-full" onClick={() => handleVerifyCode()} disabled={isLoading || code.length !== CODE_LENGTH}>
                  {isLoading && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
                  Sign in
                </Button>
                <div className="flex items-center justify-between text-sm">
                  <Button type="button" variant="link" className="px-0 text-muted-foreground" onClick={backToStart}>
                    <ArrowLeft className="mr-1 h-4 w-4" />
                    Use a different email
                  </Button>
                  <Button type="button" variant="link" className="px-0" onClick={() => handleSendCode()} disabled={isLoading || resendIn > 0}>
                    {resendIn > 0 ? `Resend in ${resendIn}s` : 'Resend code'}
                  </Button>
                </div>
              </>
            )}

            {step === 'password' && (
              <>
                <Tabs value={passwordMode} onValueChange={(v) => setPasswordMode(v as 'signin' | 'signup')}>
                  <TabsList className="grid w-full grid-cols-2">
                    <TabsTrigger value="signin">Sign In</TabsTrigger>
                    <TabsTrigger value="signup">Sign Up</TabsTrigger>
                  </TabsList>
                </Tabs>
                <form onSubmit={handlePassword} className="space-y-4">
                  {passwordMode === 'signup' && (
                    <div className="grid grid-cols-2 gap-4">
                      <div className="space-y-2">
                        <Label htmlFor="firstName">First Name</Label>
                        <Input id="firstName" autoComplete="given-name" placeholder="John" value={firstName}
                          onChange={(e) => setFirstName(e.target.value)} required disabled={isLoading} />
                      </div>
                      <div className="space-y-2">
                        <Label htmlFor="lastName">Last Name</Label>
                        <Input id="lastName" autoComplete="family-name" placeholder="Doe" value={lastName}
                          onChange={(e) => setLastName(e.target.value)} required disabled={isLoading} />
                      </div>
                    </div>
                  )}
                  <div className="space-y-2">
                    <Label htmlFor="password-email">Email</Label>
                    <Input id="password-email" type="email" autoComplete="email" placeholder="you@example.com" value={email}
                      onChange={(e) => setEmail(e.target.value)} required disabled={isLoading} />
                  </div>
                  <div className="space-y-2">
                    <Label htmlFor="password">Password</Label>
                    <Input id="password" type="password" placeholder="••••••••" value={password}
                      autoComplete={passwordMode === 'signin' ? 'current-password' : 'new-password'}
                      onChange={(e) => setPassword(e.target.value)} required disabled={isLoading} />
                  </div>
                  <Button type="submit" className="w-full" disabled={isLoading}>
                    {isLoading && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
                    {passwordMode === 'signin' ? 'Sign In' : 'Create Account'}
                  </Button>
                </form>
                {passwordMode === 'signin' && (
                  <p className="text-sm text-muted-foreground text-center">
                    Forgot your password? Go back and sign in with an email code instead.
                  </p>
                )}
                <Button type="button" variant="link" className="w-full text-muted-foreground" onClick={backToStart}>
                  <ArrowLeft className="mr-1 h-4 w-4" />
                  Other sign-in options
                </Button>
              </>
            )}

            {step === 'name' && (
              <form onSubmit={handleSaveName} className="space-y-4">
                <div className="grid grid-cols-2 gap-4">
                  <div className="space-y-2">
                    <Label htmlFor="name-first">First Name</Label>
                    <Input id="name-first" autoComplete="given-name" value={firstName}
                      onChange={(e) => setFirstName(e.target.value)} required disabled={isLoading} autoFocus />
                  </div>
                  <div className="space-y-2">
                    <Label htmlFor="name-last">Last Name</Label>
                    <Input id="name-last" autoComplete="family-name" value={lastName}
                      onChange={(e) => setLastName(e.target.value)} required disabled={isLoading} />
                  </div>
                </div>
                <Button type="submit" className="w-full" disabled={isLoading}>
                  {isLoading && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
                  Continue
                </Button>
              </form>
            )}
          </CardContent>
        </Card>
      </div>
    </div>
  );
}
