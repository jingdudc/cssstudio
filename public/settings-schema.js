// settings-schema.js
// Schema-driven Settings Panel for CSS Studio (v2 settings paths)

export const SETTINGS_SCHEMA = [
  {
    id: 'general',
    title: 'General',
    description: 'Language, timezone, UI preferences.',
    fields: [
      { type: 'select', path: 'ui.language', label: 'Language', options: [
        { value: 'en', label: 'English' },
        { value: 'zh', label: '中文' },
      ]},
      { type: 'text', path: 'ui.timezone', label: 'Timezone', placeholder: 'America/New_York' },
      { type: 'color', path: 'ui.accentColor', label: 'Accent Color' },
      { type: 'toggle', path: 'ui.reducedMotion', label: 'Reduce motion' },
    ],
  },

  {
    id: 'brand',
    title: 'Brand & Home',
    description: 'Site identity and landing behavior.',
    fields: [
      { type: 'text', path: 'site.brandName', label: 'Brand name', maxLen: 80 },
      { type: 'text', path: 'site.tagline', label: 'Tagline', maxLen: 120 },
      { type: 'text', path: 'site.wakeWord', label: 'Wake word', maxLen: 32 },
      { type: 'text', path: 'site.logo.mainText', label: 'Logo main text', maxLen: 12 },
      { type: 'text', path: 'site.logo.subText', label: 'Logo sub text', maxLen: 12 },

      { type: 'select', path: 'site.home.landingMode', label: 'Landing mode', options: [
        { value: 'studio', label: 'Studio (default)' },
        { value: 'profile', label: 'Profile' },
        { value: 'works', label: 'Works center' },
      ]},
      { type: 'text', path: 'site.home.profileVanityPath', label: 'Profile vanity path (optional)', placeholder: 'e.g. jingdu' },
    ],
  },

  {
    id: 'visual',
    title: 'Visuals',
    description: 'Disc / aura / animation parameters.',
    fields: [
      { type: 'text', path: 'visuals.bgPreset', label: 'Background preset', placeholder: 'green_mystic' },

      { type: 'range', path: 'visuals.disc.size', label: 'Disc size', min: 120, max: 640, step: 1, unit: 'px' },
      { type: 'range', path: 'visuals.disc.aura', label: 'Aura', min: 0, max: 80, step: 1 },
      { type: 'range', path: 'visuals.disc.breathSeconds', label: 'Breath seconds', min: 0.6, max: 12, step: 0.1, unit: 's' },
      { type: 'range', path: 'visuals.disc.swirl', label: 'Swirl', min: 0, max: 2, step: 0.01 },
      { type: 'range', path: 'visuals.disc.drift', label: 'Drift', min: 0, max: 2, step: 0.01 },
    ],
  },

  {
    id: 'playback',
    title: 'Playback',
    description: 'User-owned autoplay: opt-in, configurable, never forced.',
    fields: [
      { type: 'toggle', path: 'playback.enabled', label: 'Enable playback system' },

      { type: 'toggle', path: 'playback.autoplay.enabled', label: 'Autoplay (opt-in)' },
      { type: 'toggle', path: 'playback.autoplay.respectBrowserPolicy', label: 'Respect browser autoplay policy' },
      { type: 'toggle', path: 'playback.autoplay.rememberUserChoice', label: 'Remember my choice' },

      { type: 'group', label: 'Autoplay triggers', fields: [
        { type: 'toggle', path: 'playback.autoplay.startOn.homeEnter', label: 'Start when entering Home' },
        { type: 'toggle', path: 'playback.autoplay.startOn.afterLogin', label: 'Start after login' },
        { type: 'toggle', path: 'playback.autoplay.startOn.worksEnter', label: 'Start when entering Works' },
        { type: 'toggle', path: 'playback.autoplay.startOn.profileEnter', label: 'Start when entering Profile' },
      ]},

      { type: 'select', path: 'playback.autoplay.mode', label: 'Mode', options: [
        { value: 'audio', label: 'Audio' },
        { value: 'video', label: 'Video (future)' },
      ]},

      { type: 'range', path: 'playback.autoplay.volume', label: 'Volume', min: 0, max: 1, step: 0.01 },
      { type: 'range', path: 'playback.autoplay.fadeInMs', label: 'Fade-in', min: 0, max: 5000, step: 50, unit: 'ms' },
      { type: 'toggle', path: 'playback.autoplay.resumeLastPosition', label: 'Resume last position' },

      { type: 'select', path: 'playback.autoplay.source.type', label: 'Autoplay source', options: [
        { value: 'none', label: 'None' },
        { value: 'track', label: 'Single track (id)' },
        { value: 'playlist', label: 'Playlist (id)' },
        { value: 'liked', label: 'My liked list' },
        { value: 'featured', label: 'Featured (future)' },
      ]},
      { type: 'text', path: 'playback.autoplay.source.id', label: 'Source id (if needed)', placeholder: 'trackId / playlistId' },

      { type: 'select', path: 'playback.player.ui', label: 'Player UI', options: [
        { value: 'mini', label: 'Mini' },
        { value: 'full', label: 'Full' },
        { value: 'off', label: 'Off' },
      ]},
      { type: 'toggle', path: 'playback.player.showNowPlaying', label: 'Show “Now Playing”' },
      { type: 'toggle', path: 'playback.player.showQueue', label: 'Show queue' },
    ],
  },

  {
    id: 'profile',
    title: 'Profile',
    description: 'Public identity & pinning.',
    fields: [
      { type: 'text', path: 'profile.displayName', label: 'Display name', maxLen: 60 },
      { type: 'textarea', path: 'profile.bio', label: 'Bio', maxLen: 500 },

      { type: 'select', path: 'profile.theme.bannerType', label: 'Banner type', options: [
        { value: 'none', label: 'None' },
        { value: 'image', label: 'Image' },
        { value: 'video', label: 'Video (future)' },
      ]},
      { type: 'text', path: 'profile.theme.bannerUrl', label: 'Banner URL', placeholder: 'https://...' },

      { type: 'select', path: 'profile.pinned.type', label: 'Pinned item type', options: [
        { value: 'none', label: 'None' },
        { value: 'track', label: 'Track' },
        { value: 'playlist', label: 'Playlist' },
        { value: 'work', label: 'Work (future)' },
      ]},
      { type: 'text', path: 'profile.pinned.id', label: 'Pinned item id' },
    ],
  },

  {
    id: 'privacy',
    title: 'Privacy',
    description: 'User choice & visibility controls.',
    fields: [
      { type: 'toggle', path: 'privacy.discoverable', label: 'Discoverable profile' },
      { type: 'toggle', path: 'privacy.showEmail', label: 'Show email publicly' },
      { type: 'select', path: 'privacy.allowComments', label: 'Comments', options: [
        { value: 'off', label: 'Off' },
        { value: 'friends', label: 'Friends (future)' },
        { value: 'public', label: 'Public' },
      ]},
      { type: 'toggle', path: 'privacy.allowLikes', label: 'Allow likes' },
    ],
  },

  {
    id: 'domain',
    title: 'Custom Domain',
    description: 'Domain binding (token is server-managed).',
    fields: [
      { type: 'toggle', path: 'integrations.customDomain.enabled', label: 'Enable custom domain' },
      { type: 'text', path: 'integrations.customDomain.domain', label: 'Domain', placeholder: 'example.com' },
      // dnsTxtToken + verifiedAt are intentionally NOT editable on client
    ],
  },
];
