originConditions = [
  'HostWildcardCondition', 'HostRegexCondition', 'GeositeCondition'
  'IpCondition', 'HostLevelsCondition', 'BypassCondition'
  'TrueCondition', 'FalseCondition'
]

parseHttpUrl = (url) ->
  return null unless typeof url == 'string'
  try
    parsed = new URL(url)
    return null unless parsed.protocol in ['http:', 'https:']
    parsed.username = ''
    parsed.password = ''
    parsed.hash = ''
    parsed
  catch _
    null

requestForUrl = (url, conditions) ->
  # Chromium exposes only the origin to PAC for HTTPS requests.
  pacUrl = if url.protocol == 'https:' then url.origin + '/' else url.href
  conditions.requestFromUrl(pacUrl)

isImplicitBypass = (url) ->
  host = url.hostname.replace(/\.$/, '')
  return true if /(^|\.)localhost$/.test(host)
  if host == 'loopback' and globalThis.navigator?.platform == 'Win32'
    return true
  if host[0] == '['
    return true if host in ['[::]', '[::1]', '[::ffff:0:0]']
    return /^\[(?:fe[89ab][a-f0-9]:|::ffff:(?:7f[a-f0-9]{2}|a9fe):)/.test(host)
  host == '0.0.0.0' or /^(127(\.\d+){3}|169\.254(\.\d+){2})$/.test(host)

bypassesFixedProxy = (profile, url, request, conditions, implicit) ->
  # Native fixed-server bypass rules use the effective port.
  port = url.port or (if url.protocol == 'https:' then '443' else '80')
  bypassRequest = Object.assign({}, request,
    url: "#{url.protocol}//#{url.hostname}:#{port}#{url.pathname}")
  for condition in (profile.bypassList ? []) by -1
    pattern = condition.pattern?.trim().toLowerCase()
    if pattern == '<-loopback>'
      return false if implicit
      continue
    if condition.conditionType == 'BypassCondition' and
        pattern? and pattern != condition.pattern
      condition = {conditionType: 'BypassCondition', pattern: pattern}
    return true if conditions.match(condition, bypassRequest)
  implicit

shouldEnableForMatch = (match, url, request, conditions) ->
  return false unless match?.profile?.profileType == 'FixedProfile'
  results = match.results
  result = results?[results.length - 1]
  return false unless Array.isArray(result) and
    /^(PROXY|HTTPS|SOCKS|SOCKS5) /.test(result[0])
  proxy = result[2]
  return false unless typeof proxy?.host == 'string' and proxy.host.trim()
  nativeFixed = results.length == 1
  if proxy.port? or not nativeFixed
    port = Number(proxy.port)
    return false unless Number.isInteger(port) and 0 < port <= 65535
  implicit = isImplicitBypass(url)
  return not implicit unless nativeFixed
  not bypassesFixedProxy(match.profile, url, request, conditions, implicit)

# HTTPS PAC inputs have no path. For HTTP, an earlier URL rule can send an
# API call direct even when the page matched a host rule or the default.
canShareOrigin = (url, match, options, profiles) ->
  return true if url.protocol == 'https:'
  profile = if options._tempProfileActive
    options._tempProfile
  else
    options.currentProfile()
  for result in match.results
    return false unless profile?
    if profile.profileType == 'FixedProfile'
      return (profile.bypassList ? []).every (condition) ->
        condition.conditionType == 'BypassCondition'
    return false unless profiles.isInclusive(profile)
    for rule in profiles.analyze(profile).analyzed
      return false unless rule.condition.conditionType in originConditions
      break if rule == result
    profile = if Array.isArray(result)
      profiles.byKey(result[0], options.getAll())
    else
      options.profile(result.profileName)
  false

languageHeaderValue = (language) ->
  return '' unless typeof language == 'string' and language.length
  base = language.split('-')[0]
  return language if base.toLowerCase() == language.toLowerCase()
  language + ',' + base + ';q=0.9'

buildLanguageHeaderRule = (id, tabId, url, language,
    type = 'main_frame', shareOrigin = false) ->
  url = parseHttpUrl(url)
  return null unless url and Number.isInteger(tabId) and tabId >= 0
  originOnly = type == 'xmlhttprequest' and shareOrigin
  target = if originOnly then url.origin + '/' else url.href
  escapedUrl = target.replace(/[.*+?^$(){}|[\]\\]/g, '\\$&')
  {
    id: id
    priority: 1
    action:
      type: 'modifyHeaders'
      requestHeaders: [{
        header: 'Accept-Language'
        operation: 'set'
        value: languageHeaderValue(language)
      }]
    condition:
      tabIds: [tabId]
      resourceTypes: [type]
      regexFilter: '^' + escapedUrl + (if originOnly then '' else '$')
      isUrlFilterCaseSensitive: true
  }

module.exports = {
  parseHttpUrl
  requestForUrl
  shouldEnableForMatch
  canShareOrigin
  languageHeaderValue
  buildLanguageHeaderRule
}
