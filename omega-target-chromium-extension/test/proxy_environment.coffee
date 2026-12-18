expect = require('chai').expect
OmegaTarget = require('../../omega-target/index.coffee')
{Profiles} = OmegaTarget.OmegaPac
Promise = OmegaTarget.Promise
{Options} = OmegaTarget
Match = require('../src/module/proxy_environment_match')

# The generated browser bundle expects Browserify's process shim.
targetPath = require.resolve('omega-target')
cachedTarget = require.cache[targetPath]
try
  require.cache[targetPath] = {loaded: true, exports: OmegaTarget}
  Manager = require('../src/module/proxy_environment')
finally
  if cachedTarget?
    require.cache[targetPath] = cachedTarget
  else
    delete require.cache[targetPath]

bypass = (pattern) -> {conditionType: 'BypassCondition', pattern}
rule = (pattern, profileName, conditionType = 'HostWildcardCondition') ->
  {profileName, condition: {conditionType, pattern}}

createOptions = (currentProfile) ->
  proxy = {scheme: 'http', host: 'proxy.example', port: 8080}
  options = Object.create(Options.prototype)
  options.ready = Promise.resolve()
  options.proxyNotControllable = -> false
  options._currentProfileName = currentProfile
  options._options =
    '-proxyEnvironmentEnabled': true
    '-proxyEnvironmentTimezone': 'Asia/Tokyo'
    '-proxyEnvironmentLanguage': 'ja-JP'
    '+fixed': Profiles.create({
      name: 'fixed'
      profileType: 'FixedProfile'
      fallbackProxy: proxy
      bypassList: [
        bypass('bypass.example')
        bypass('DEFAULT-PORT.example:443')
      ]
    })
    '+http only': Profiles.create({
      name: 'http only'
      profileType: 'FixedProfile'
      proxyForHttp: proxy
    })
    '+auto': Profiles.create({
      name: 'auto'
      profileType: 'SwitchProfile'
      defaultProfileName: 'fixed'
      rules: [
        rule('direct.example', 'direct')
        rule('http-only.example', 'http only')
        rule('nested.example', 'nested')
        rule('pac.example', 'pac')
        rule('missing.example', 'missing')
      ]
    })
    '+paths': Profiles.create({
      name: 'paths'
      profileType: 'SwitchProfile'
      defaultProfileName: 'direct'
      rules: [
        rule('*://paths.example/Proxy?x=1', 'fixed', 'UrlWildcardCondition')
      ]
    })
    '+nested': Profiles.create({
      name: 'nested'
      profileType: 'VirtualProfile'
      defaultProfileName: 'fixed'
    })
    '+pac': Profiles.create('pac', 'PacProfile')
  options

createManager = (options) ->
  new Manager(options, {error: (message, error) -> throw error})

checkEnabled = (manager, url, enabled) ->
  manager.resolve(url).then (state) ->
    expect(state.enabled, url).to.equal(enabled)

describe 'proxy environment route', ->
  it 'enables explicit, nested, and default fixed proxy routes', ->
    manager = createManager(createOptions('auto'))
    Promise.all([
      checkEnabled(manager, 'http://http-only.example/', true)
      checkEnabled(manager, 'https://nested.example/', true)
      checkEnabled(manager, 'https://default.example/', true)
    ])

  it 'honors bypasses and missing protocol servers after a match', ->
    manager = createManager(createOptions('auto'))
    Promise.all([
      checkEnabled(manager, 'https://bypass.example/', false)
      checkEnabled(manager, 'https://http-only.example/', false)
    ])

  it 'enables a temporary rule and keeps its direct default native', ->
    options = createOptions('direct')
    options._tempProfileActive = true
    options._tempProfile = Profiles.create({
      name: ''
      profileType: 'SwitchProfile'
      defaultProfileName: 'direct'
      rules: [rule('temporary.example', 'fixed')]
    })
    manager = createManager(options)
    Promise.all([
      checkEnabled(manager, 'https://temporary.example/', true)
      checkEnabled(manager, 'https://default.example/', false)
    ])

  it 'resolves a rule-list match and its fallback', ->
    options = createOptions('list')
    options._options['+list'] = Profiles.create({
      name: 'list'
      profileType: 'RuleListProfile'
      format: 'Switchy'
      matchProfileName: 'fixed'
      defaultProfileName: 'direct'
      ruleList: '[SwitchyOmega Conditions]\n*.listed.example'
    })
    manager = createManager(options)
    Promise.all([
      checkEnabled(manager, 'https://www.listed.example/', true)
      checkEnabled(manager, 'https://default.example/', false)
    ])

  it 'checks each URL in manual mode, including effective-port bypass', ->
    manager = createManager(createOptions('fixed'))
    Promise.all([
      checkEnabled(manager, 'https://default.example/', true)
      checkEnabled(manager, 'https://bypass.example/', false)
      checkEnabled(manager, 'https://default-port.example/', false)
      checkEnabled(manager, 'https://default-port.example:8443/', true)
    ])

  it 'honors Chromium implicit bypasses in fixed and PAC modes', ->
    nativeManager = createManager(createOptions('fixed'))
    generated = createManager(createOptions('auto'))
    urls = [
      'http://localhost./'
      'http://alias.localhost/'
      'http://127.12.34.56/'
      'http://169.254.1.2/'
      'http://[fe80::1]/'
      'http://[::ffff:127.0.0.2]/'
    ]
    Promise.all(checkEnabled(nativeManager, url, false) for url in urls).then ->
      Promise.all(checkEnabled(generated, url, false) for url in urls)
    .then -> checkEnabled(nativeManager, 'http://127.example/', true)

  it 'uses only the origin for HTTPS, and the path and query for HTTP', ->
    manager = createManager(createOptions('paths'))
    Promise.all([
      checkEnabled(manager, 'http://paths.example/Proxy?x=1#fragment', true)
      checkEnabled(manager, 'https://paths.example/Proxy?x=1', false)
      checkEnabled(manager, 'http://paths.example/Direct?x=1', false)
    ])

  it 'keeps direct, system, PAC, and unresolved routes native', ->
    manager = createManager(createOptions('auto'))
    Promise.all([
      checkEnabled(manager, 'https://direct.example/', false)
      checkEnabled(manager, 'https://pac.example/', false)
      checkEnabled(manager, 'https://missing.example/', false)
      checkEnabled(createManager(createOptions('system')),
        'https://default.example/', false)
      checkEnabled(createManager(createOptions('pac')),
        'https://default.example/', false)
    ])

  it 'uses the sender frame URL for its own state', ->
    manager = createManager(createOptions('auto'))
    Promise.all([
      manager.getForSender({tab: {id: 42}, frameId: 1, url: 'about:blank'})
        .then (state) -> expect(state.enabled).to.equal(false)
      manager.getForSender({
        tab: {id: 42}
        frameId: 2
        url: 'https://nested.example/'
      }).then (state) -> expect(state.enabled).to.equal(true)
    ])

describe 'proxy environment request header', ->
  it 'builds an Accept-Language value from the configured locale', ->
    expect(Match.languageHeaderValue('en-US')).to.equal('en-US,en;q=0.9')
    expect(Match.languageHeaderValue('zh-CN')).to.equal('zh-CN,zh;q=0.9')
    expect(Match.languageHeaderValue('de')).to.equal('de')

  it 'matches the exact, case-sensitive main document URL within one tab', ->
    url = 'https://proxy.example/Path+?value=*'
    headerRule = Match.buildLanguageHeaderRule(1500000000, 42, url, 'en-US')
    expect(headerRule.action.requestHeaders[0]).to.deep.equal({
      header: 'Accept-Language'
      operation: 'set'
      value: 'en-US,en;q=0.9'
    })
    expect(headerRule.condition.tabIds).to.deep.equal([42])
    expect(headerRule.condition.resourceTypes).to.deep.equal(['main_frame'])
    expect(headerRule.condition.isUrlFilterCaseSensitive).to.equal(true)
    filter = new RegExp(headerRule.condition.regexFilter)
    expect(filter.test(url)).to.equal(true)
    expect(filter.test(url + '&extra=1')).to.equal(false)
    expect(filter.test(url.replace('Path', 'path'))).to.equal(false)
    expect(filter.test(url.replace('*', 'other'))).to.equal(false)
    withFragment = Match.buildLanguageHeaderRule(1, 42, url + '#part', 'en-US')
    expect(withFragment.condition.regexFilter).to.equal(
      headerRule.condition.regexFilter)
    expect(Match.buildLanguageHeaderRule(1, null, url, 'en-US')).to.equal(null)

  describe 'session rules', ->
    manager = rules = previousChrome = null

    beforeEach ->
      previousChrome = global.chrome
      rules = {}
      global.chrome =
        scripting: {registerContentScripts: -> null}
        webNavigation: {}
        declarativeNetRequest:
          getSessionRules: -> Promise.resolve(Object.values(rules))
          updateSessionRules: ({removeRuleIds, addRules}) ->
            delete rules[id] for id in removeRuleIds ? []
            rules[headerRule.id] = headerRule for headerRule in addRules ? []
            Promise.resolve()
      manager = createManager(createOptions('auto'))

    afterEach ->
      clearTimeout(manager._refreshTimer)
      global.chrome = previousChrome

    apiFilter = ->
      xhr = Object.values(rules).find (entry) ->
        entry.condition.resourceTypes.join() == 'xmlhttprequest'
      new RegExp(xhr.condition.regexFilter)

    it 'aligns same-origin fetch and XHR before responding to the page', ->
      sender = {tab: {id: 42}, frameId: 0, url: 'https://check.example/'}
      manager.getForSender(sender).then (state) ->
        expect(state.language).to.equal('ja-JP')
        expect(Object.keys(rules)).to.have.length(2)
        for entry in Object.values(rules)
          expect(entry.condition.tabIds).to.deep.equal([42])
          expect(entry.action.requestHeaders[0].value).to.equal(
            'ja-JP,ja;q=0.9')
        filter = apiFilter()
        expect(filter.test('https://check.example/api/ip?x=1')).to.equal(true)
        for url in [
          'http://check.example/api/ip'
          'https://check.example:8443/api/ip'
          'https://check.example.net/api/ip'
          'https://other.check.example/api/ip'
          'https://direct.example/api/ip'
        ]
          expect(filter.test(url), url).to.equal(false)

    it 'shares HTTP origins for fixed and host-based routes', ->
      Promise.each ['fixed', 'auto'], (name) ->
        manager = createManager(createOptions(name))
        manager.prepareNavigation(42, 'http://nested.example:8000/a').then ->
          filter = apiFilter()
          expect(filter.test('http://nested.example:8000/api')).to.equal(true)
          expect(filter.test('http://nested.example/api')).to.equal(false)

    it 'keeps HTTP path matches exact, including earlier direct rules', ->
      manager = createManager(createOptions('paths'))
      url = 'http://paths.example/Proxy?x=1'
      manager.prepareNavigation(42, url).then ->
        expect(apiFilter().test(url)).to.equal(true)
        expect(apiFilter().test('http://paths.example/api')).to.equal(false)
        options = createOptions('auto')
        options.currentProfile().rules.unshift(
          rule('http://*/api/*', 'direct', 'UrlWildcardCondition'))
        manager = createManager(options)
        manager.prepareNavigation(42, 'http://other.example/')
      .then ->
        expect(apiFilter().test('http://other.example/api/ip')).to.equal(false)
        manager.prepareNavigation(42, 'https://other.example/')
      .then ->
        expect(apiFilter().test('https://other.example/api/ip')).to.equal(true)

    it 'restores both rules and keeps iframe state independent', ->
      manager.prepareNavigation(42, 'https://first.example/').then ->
        manager = createManager(createOptions('auto'))
        manager._restoreHeaderRules()
      .then ->
        manager.getForSender({
          tab: {id: 42}, frameId: 1, url: 'https://other.example/'
        })
      .then ->
        expect(apiFilter().test('https://first.example/api/ip')).to.equal(true)
        expect(apiFilter().test('https://other.example/api/ip')).to.equal(false)
        manager.onTabRemoved(42)
      .then -> expect(Object.keys(rules)).to.deep.equal([])

    it 'replaces same-language rules when navigating, and removes on direct', ->
      manager.prepareNavigation(42, 'https://first.example/').then ->
        [first] = Object.values(rules)
        manager.prepareNavigation(42, 'https://second.example/').then ->
          [second] = Object.values(rules)
          expect(second.id).to.equal(first.id)
          expect(second.condition.regexFilter).not.to.equal(
            first.condition.regexFilter)
          manager.prepareNavigation(42, 'https://direct.example/')
      .then -> expect(Object.keys(rules)).to.deep.equal([])

    it 'removes old global and broad tab rules during restoration', ->
      rules[1499999999] = {id: 1499999999}
      rules[1500000000] = {
        id: 1500000000
        condition: {tabIds: [42], urlFilter: '|http'}
      }
      rules[100] = {id: 100}
      manager._restoreHeaderRules().then ->
        expect(Object.keys(rules)).to.deep.equal(['100'])

    it 'clears rules on option changes and tab closure', ->
      manager.prepareNavigation(42, 'https://default.example/').then ->
        manager.prepareNavigation(43, 'https://default.example/')
      .then -> manager.onTabRemoved(42)
      .then ->
        expect(Object.keys(rules)).to.have.length(2)
        for remaining in Object.values(rules)
          expect(remaining.condition.tabIds).to.deep.equal([43])
        manager.scheduleRefreshAll()
        manager._headerRuleQueue
      .then -> expect(Object.keys(rules)).to.deep.equal([])
