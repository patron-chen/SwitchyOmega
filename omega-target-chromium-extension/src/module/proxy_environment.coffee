OmegaTarget = require('omega-target')
OmegaPac = OmegaTarget.OmegaPac
Promise = OmegaTarget.Promise
Match = require('./proxy_environment_match')

ISOLATED_SCRIPT_ID = 'zero-omega-proxy-environment-isolated'
MAIN_SCRIPT_ID = 'zero-omega-proxy-environment-main'
SCRIPT_IDS = [ISOLATED_SCRIPT_ID, MAIN_SCRIPT_ID]
ENVIRONMENT_OPTION_KEYS = [
  '-proxyEnvironmentEnabled'
  '-proxyEnvironmentTimezone'
  '-proxyEnvironmentLanguage'
  '-proxyEnvironmentProfiles'
  '-proxyEnvironmentActiveProfileId'
]
LEGACY_GLOBAL_HEADER_RULE_ID = 1499999999
HEADER_RULE_ID_MIN = 1500000000
HEADER_RULE_ID_MAX = 1500004999

class ProxyEnvironmentManager
  constructor: (@options, @log) ->
    @_settingsRevision = 0
    @_refreshTimer = null
    @_watchStop = null
    @_lastResolveErrorAt = 0
    @_headerRulesByTab = {}
    @_headerRuleIds = {}
    @_nextHeaderRuleId = HEADER_RULE_ID_MIN
    @_headerRuleQueue = Promise.resolve()
    @_headerRuleReady = Promise.resolve()

  supported: ->
    not globalThis.localStorage and
      chrome?.scripting?.registerContentScripts? and chrome?.webNavigation?

  init: ->
    return Promise.resolve(false) unless @supported()

    chrome.webNavigation.onBeforeNavigate.addListener(
      @onBeforeNavigate.bind(this))
    chrome.webNavigation.onCommitted.addListener(@onCommitted.bind(this))
    chrome.webNavigation.onHistoryStateUpdated?.addListener(
      @onHistoryStateUpdated.bind(this))
    chrome.tabs.onRemoved.addListener(@onTabRemoved.bind(this))

    @_watchStop = @options.watch (changes) =>
      return unless @_changesAffectEnvironment(changes)
      @scheduleRefreshAll()

    @_headerRuleReady = @_restoreHeaderRules()
    @options.ready.then(=> Promise.all([
      @registerScripts()
      @_headerRuleReady
    ])).then(=>
      @refreshAll()
      true
    ).catch((error) =>
      @log.error('Failed to initialize proxy environment scripts', error)
      false
    )

  registerScripts: ->
    chrome.scripting.getRegisteredContentScripts(ids: SCRIPT_IDS).then(
      (registered) ->
        return false if registered.length == SCRIPT_IDS.length
        chrome.scripting.unregisterContentScripts(ids: SCRIPT_IDS)
          .catch(-> null)
    ).then (register) ->
      return false if register == false
      chrome.scripting.registerContentScripts [
        {
          id: ISOLATED_SCRIPT_ID
          world: 'ISOLATED'
          matches: ['*://*/*']
          matchOriginAsFallback: true
          allFrames: true
          runAt: 'document_start'
          persistAcrossSessions: true
          js: ['proxy-environment/isolated.js']
        }
        {
          id: MAIN_SCRIPT_ID
          world: 'MAIN'
          matches: ['*://*/*']
          matchOriginAsFallback: true
          allFrames: true
          runAt: 'document_start'
          persistAcrossSessions: true
          js: ['proxy-environment/main.js']
        }
      ]

  getForSender: (sender) ->
    @_frameState(sender?.tab?.id, sender?.frameId, sender?.url)

  resolve: (url) ->
    @options.ready.then =>
      config = @_config()
      return @_disabledState('disabled', config) unless config.configured
      if @options.isSystem() or @options.proxyNotControllable()
        return @_disabledState('unknown-proxy', config)
      parsedUrl = Match.parseHttpUrl(url)
      return @_disabledState('non-http-url', config) unless parsedUrl
      revision = @_settingsRevision
      request = Match.requestForUrl(parsedUrl, OmegaPac.Conditions)
      @options.matchProfile(request).then (match) =>
        if revision != @_settingsRevision
          return @_disabledState('settings-changed')
        enabled = Match.shouldEnableForMatch(
          match, parsedUrl, request, OmegaPac.Conditions)
        {
          enabled: enabled
          shareOrigin: enabled and Match.canShareOrigin(
            parsedUrl, match, @options, OmegaPac.Profiles)
          timezone: config.timezone
          language: config.language
          profileName: match?.profile?.name ? ''
          reason: if enabled then 'proxy-route' else 'no-proxy-route'
        }
    .catch((error) =>
      now = Date.now()
      if now - @_lastResolveErrorAt >= 60000
        @_lastResolveErrorAt = now
        @log.error('Failed to resolve proxy environment', error)
      @_disabledState('match-error')
    )

  onBeforeNavigate: (details) ->
    @prepareNavigation(details.tabId, details.url) if details.frameId == 0

  prepareNavigation: (tabId, url) ->
    @_queueHeaderRule(tabId, url)

  onCommitted: (details) ->
    @_updateFrame(details)

  onHistoryStateUpdated: (details) ->
    @_updateFrame(details)

  onTabRemoved: (tabId) ->
    @_queueHeaderRule(tabId)

  refreshAll: ->
    return unless @supported()
    chrome.tabs.query {}, (tabs) =>
      return if chrome.runtime.lastError
      for tab in tabs when tab.id?
        do (tab) =>
          chrome.webNavigation.getAllFrames {tabId: tab.id}, (frames) =>
            return if chrome.runtime.lastError or not frames
            for frame in frames
              @_updateFrame(Object.assign({tabId: tab.id}, frame))

  scheduleRefreshAll: ->
    return unless @supported()
    @_settingsRevision++
    @_queueHeaderWork(=> @_clearHeaderRules())
    clearTimeout(@_refreshTimer) if @_refreshTimer?
    @_refreshTimer = setTimeout((=> @refreshAll()), 50)

  _frameState: (tabId, frameId, url) ->
    state = @resolve(url)
    return state unless frameId == 0 and tabId?
    # Install both rules before reporting the language to the main document.
    @_queueHeaderRule(tabId, url, state).then(-> state)

  _updateFrame: (details) ->
    revision = @_settingsRevision
    @_frameState(details.tabId, details.frameId, details.url).then (state) =>
      return unless details.documentId? and revision == @_settingsRevision
      chrome.tabs.sendMessage details.tabId, {
        method: 'proxyEnvironment.update'
        url: details.url
        state: state
      }, {documentId: details.documentId}, -> chrome.runtime.lastError

  _restoreHeaderRules: ->
    api = chrome?.declarativeNetRequest
    return Promise.resolve(false) unless api?.getSessionRules?
    Promise.resolve(api.getSessionRules()).then (rules) =>
      removeRuleIds = []
      for rule in rules ? [] when @_isHeaderRuleId(rule.id)
        condition = rule.condition
        if rule.id != LEGACY_GLOBAL_HEADER_RULE_ID and
            condition?.tabIds?.length == 1 and condition.regexFilter? and
            condition.resourceTypes?.join() in
              ['main_frame', 'xmlhttprequest'] and
            rule.action?.requestHeaders?[0]?.value?
          @_rememberHeaderRule(rule)
        else
          removeRuleIds.push(rule.id)
      return api.updateSessionRules({removeRuleIds}) if removeRuleIds.length
      true
    .catch((error) =>
      @log.error('Failed to restore proxy environment header rules', error)
      false
    )

  _queueHeaderRule: (tabId, url, getState) ->
    return Promise.resolve(false) unless tabId? and tabId >= 0
    revision = @_settingsRevision
    @_queueHeaderWork =>
      return false if url? and revision != @_settingsRevision
      getState ?= @resolve(url) if url?
      Promise.resolve(getState).then (state) =>
        return false if url? and revision != @_settingsRevision
        @_updateHeaderRule(tabId, url, state)

  _queueHeaderWork: (update) ->
    api = chrome?.declarativeNetRequest
    return Promise.resolve(false) unless api?.updateSessionRules?
    @_headerRuleQueue = @_headerRuleQueue.then(=>
      @_headerRuleReady
    ).then(update).catch((error) =>
      now = Date.now()
      if now - @_lastResolveErrorAt >= 60000
        @_lastResolveErrorAt = now
        @log.error('Failed to update Accept-Language header', error)
      false
    )

  _clearHeaderRules: ->
    removeRuleIds = Object.keys(@_headerRuleIds).map(Number)
    return true unless removeRuleIds.length
    Promise.resolve(chrome.declarativeNetRequest.updateSessionRules({
      removeRuleIds: removeRuleIds
    })).then =>
      @_headerRulesByTab = {}
      @_headerRuleIds = {}
      true

  _updateHeaderRule: (tabId, url, state) ->
    current = @_headerRulesByTab[tabId] ? {}
    removeRuleIds = (rule.id for own type, rule of current)
    addRules = []
    if state?.enabled
      for type in ['main_frame', 'xmlhttprequest']
        id = current[type]?.id ? @_allocateHeaderRuleId(addRules[0]?.id)
        unless id?
          throw new Error('No proxy environment header rule IDs available')
        rule = Match.buildLanguageHeaderRule(id, tabId, url, state.language,
          type, state.shareOrigin)
        addRules.push(rule) if rule?
    if removeRuleIds.length == addRules.length and addRules.every (rule) ->
      previous = current[rule.condition.resourceTypes[0]]
      previous?.filter == rule.condition.regexFilter and
        previous.value == rule.action.requestHeaders[0].value
    then return true

    # The document and its API requests must switch languages together.
    api = chrome.declarativeNetRequest
    forgetCurrent = =>
      delete @_headerRuleIds[id] for id in removeRuleIds
      delete @_headerRulesByTab[tabId]
    Promise.resolve(api.updateSessionRules({removeRuleIds, addRules})).then =>
      forgetCurrent()
      @_rememberHeaderRule(rule) for rule in addRules
      true
    .catch (error) ->
      # A rejected replacement leaves the old rules installed.
      throw error unless removeRuleIds.length and addRules.length
      Promise.resolve(api.updateSessionRules({removeRuleIds})).then ->
        forgetCurrent()
        throw error

  _rememberHeaderRule: (rule) ->
    @_headerRuleIds[rule.id] = true
    tabRules = @_headerRulesByTab[rule.condition.tabIds[0]] ?= {}
    tabRules[rule.condition.resourceTypes[0]] = {
      id: rule.id
      filter: rule.condition.regexFilter
      value: rule.action.requestHeaders[0].value
    }

  _allocateHeaderRuleId: (reserved) ->
    attempts = HEADER_RULE_ID_MAX - HEADER_RULE_ID_MIN + 1
    while attempts-- > 0
      id = @_nextHeaderRuleId
      @_nextHeaderRuleId++
      if @_nextHeaderRuleId > HEADER_RULE_ID_MAX
        @_nextHeaderRuleId = HEADER_RULE_ID_MIN
      return id unless id == reserved or @_headerRuleIds[id]
    null

  _isHeaderRuleId: (id) ->
    id == LEGACY_GLOBAL_HEADER_RULE_ID or
      id >= HEADER_RULE_ID_MIN and id <= HEADER_RULE_ID_MAX

  _changesAffectEnvironment: (changes) ->
    for own key of changes ? {}
      return true if key[0] == '+' or key in ENVIRONMENT_OPTION_KEYS
    false

  _config: ->
    all = @options.getAll() ? {}
    timezone = all['-proxyEnvironmentTimezone'] ? 'Etc/GMT'
    language = all['-proxyEnvironmentLanguage'] ? 'en-US'

    try
      timezone = new Intl.DateTimeFormat('en', {timeZone: timezone})
        .resolvedOptions().timeZone
    catch _
      timezone = 'Etc/GMT'

    try
      language = Intl.getCanonicalLocales(language)[0]
    catch _
      language = 'en-US'

    {
      configured: all['-proxyEnvironmentEnabled'] == true
      timezone: timezone
      language: language
    }

  _disabledState: (reason, config) ->
    config ?= @_config()
    {
      enabled: false
      timezone: config.timezone
      language: config.language
      profileName: ''
      reason: reason
    }

module.exports = ProxyEnvironmentManager
