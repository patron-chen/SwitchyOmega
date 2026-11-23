DEFAULT_ID = 'default'
DEFAULT_TIMEZONE = 'Etc/GMT'
DEFAULT_LANGUAGE = 'en-US'
OPTION_KEYS = [
  '-proxyEnvironmentProfiles'
  '-proxyEnvironmentActiveProfileId'
  '-proxyEnvironmentTimezone'
  '-proxyEnvironmentLanguage'
]

canonicalTimezone = (timezone) ->
  return null unless typeof timezone == 'string' and timezone.trim()
  try
    new Intl.DateTimeFormat('en', {timeZone: timezone.trim()})
      .resolvedOptions().timeZone
  catch _
    null

canonicalLanguage = (language) ->
  return null unless typeof language == 'string' and language.trim()
  try
    Intl.getCanonicalLocales(language.trim())[0] ? null
  catch _
    null

fallbackProfile = (options) ->
  timezone = canonicalTimezone(options['-proxyEnvironmentTimezone']) ?
    DEFAULT_TIMEZONE
  language = canonicalLanguage(options['-proxyEnvironmentLanguage']) ?
    DEFAULT_LANGUAGE
  {
    id: DEFAULT_ID
    name: language + ' · ' + timezone
    timezone: timezone
    language: language
  }

generatedId = (index, seen) ->
  base = 'environment-' + (index + 1)
  id = base
  suffix = 2
  while seen[id]
    id = base + '-' + suffix
    suffix++
  id

normalize = (options = {}) ->
  source = options['-proxyEnvironmentProfiles']
  source = [] unless Array.isArray(source)
  profiles = []
  seenIds = {}
  seenNames = {}
  for raw, index in source when raw and typeof raw == 'object'
    name = if typeof raw.name == 'string' then raw.name.trim() else ''
    timezone = canonicalTimezone(raw.timezone)
    language = canonicalLanguage(raw.language)
    continue unless name and timezone and language
    id = if typeof raw.id == 'string' then raw.id.trim() else ''
    id = generatedId(index, seenIds) unless id
    normalizedName = name.toLowerCase()
    continue if seenIds[id] or seenNames[normalizedName]
    seenIds[id] = true
    seenNames[normalizedName] = true
    profiles.push({id, name, timezone, language})

  # A saved timezone and language pair predates named presets.
  profiles.push(fallbackProfile(options)) unless profiles.length
  activeId = options['-proxyEnvironmentActiveProfileId']
  active = profiles.find((profile) -> profile.id == activeId) ? profiles[0]
  {
    profiles: profiles
    activeProfileId: active.id
    timezone: active.timezone
    language: active.language
  }

changesFor = (options, normalized = normalize(options)) ->
  {
    '-proxyEnvironmentProfiles': normalized.profiles
    '-proxyEnvironmentActiveProfileId': normalized.activeProfileId
    '-proxyEnvironmentTimezone': normalized.timezone
    '-proxyEnvironmentLanguage': normalized.language
  }

select = (options, id) ->
  normalized = normalize(options)
  selected = normalized.profiles.find((profile) -> profile.id == id)
  unless selected
    throw new Error('Proxy environment profile does not exist.')

  changes = changesFor(options, normalized)
  changes['-proxyEnvironmentEnabled'] = true
  changes['-proxyEnvironmentActiveProfileId'] = selected.id
  changes['-proxyEnvironmentTimezone'] = selected.timezone
  changes['-proxyEnvironmentLanguage'] = selected.language
  changed = Object.keys(changes).some (key) ->
    if key == '-proxyEnvironmentProfiles'
      return JSON.stringify(options[key]) != JSON.stringify(changes[key])
    options[key] != changes[key]
  {changes, changed}

module.exports = {
  OPTION_KEYS
  canonicalTimezone
  canonicalLanguage
  normalize
  changesFor
  select
}
