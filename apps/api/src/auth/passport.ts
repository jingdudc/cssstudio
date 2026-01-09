import passport from "passport";
import { Strategy as GoogleStrategy } from "passport-google-oauth20";
import { Strategy as GitHubStrategy } from "passport-github2";
import { Strategy as FacebookStrategy } from "passport-facebook";

export function initPassport() {
  // Google
  passport.use(new GoogleStrategy(
    {
      clientID: process.env.GOOGLE_CLIENT_ID!,
      clientSecret: process.env.GOOGLE_CLIENT_SECRET!,
      callbackURL: process.env.GOOGLE_CALLBACK_URL!,
    },
    async (_accessToken, _refreshToken, profile, done) => {
      try {
        return done(null, {
          provider: "google",
          providerUserId: profile.id,
          email: profile.emails?.[0]?.value || null,
          displayName: profile.displayName || null,
          avatarUrl: profile.photos?.[0]?.value || null,
        });
      } catch (e) {
        return done(e as any);
      }
    }
  ));

  // GitHub
  passport.use(new GitHubStrategy(
    {
      clientID: process.env.GITHUB_CLIENT_ID!,
      clientSecret: process.env.GITHUB_CLIENT_SECRET!,
      callbackURL: process.env.GITHUB_CALLBACK_URL!,
      scope: ["user:email"],
    },
    async (_accessToken, _refreshToken, profile, done) => {
      try {
        return done(null, {
          provider: "github",
          providerUserId: profile.id,
          email:
            profile.emails?.find(e => (e as any).verified)?.value ||
            profile.emails?.[0]?.value ||
            null,
          displayName: profile.displayName || profile.username || null,
          avatarUrl: profile.photos?.[0]?.value || null,
        });
      } catch (e) {
        return done(e as any);
      }
    }
  ));

  // Facebook
  passport.use(new FacebookStrategy(
    {
      clientID: process.env.FACEBOOK_APP_ID!,
      clientSecret: process.env.FACEBOOK_APP_SECRET!,
      callbackURL: process.env.FACEBOOK_CALLBACK_URL!,
      profileFields: ["id", "displayName", "photos", "email"],
    },
    async (_accessToken, _refreshToken, profile, done) => {
      try {
        const anyProfile = profile as any;
        return done(null, {
          provider: "facebook",
          providerUserId: profile.id,
          email: anyProfile.emails?.[0]?.value || anyProfile._json?.email || null,
          displayName: profile.displayName || null,
          avatarUrl: profile.photos?.[0]?.value || null,
        });
      } catch (e) {
        return done(e as any);
      }
    }
  ));

  return passport;
}
