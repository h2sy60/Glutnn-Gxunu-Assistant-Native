import Foundation

// MARK: - 桂林理工大学适配器（老正方）
//
// 登录：GET 验证码图 → POST /academic/j_acegi_security_check
// （j_username=学号，j_password=双重 MD5，j_captcha=验证码）。
// 成功标志：回包 Location 头 == "/academic/index_new.jsp"。
// 课表：GET /academic/student/currcourse/currcourse.jsdo，HTML 解析。
// 会话校验：GET /academic/showPersonalInfo.do，正文不含“请重新登录”。

enum GUTService {
    private static var school: SchoolConfig { gutSchool }
    private static var client: NetworkClient { .shared }

    // MARK: - 验证码

    /// GET 验证码图。失败返回 nil。
    static func fetchCaptchaImage() async -> Data? {
        // build 43：加毫秒级防缓存参数（专家意见）——校园网透明缓存
        // 代理会对无参 getCaptcha.do 返回缓存图片，导致用户输旧图必失败。
        guard let url = school.url("/academic/getCaptcha.do", query: ["random": "\(Int(Date().timeIntervalSince1970 * 1000))"]) else { return nil }
        do {
            let (data, _) = try await client.get(url)
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    // MARK: - 验证码预检（旧项目同款，build 67 补回）

    /// 验证码预检：旧项目 login.dart checkCaptcha + dialog.dart showCaptchaDialog
    /// 都是先调它，通过了才真正登录。POST /academic/checkCaptcha.do，
    /// captchaCode 同时放 URL 参数和 body（旧项目写法），正文 "true" 才算对。
    /// build 67：Russell 2026-11-19 10:03 让对照旧项目——原生版之前跳过这
    /// 一步、直接拿验证码去登录 POST，与旧项目流程不一致，补回。
    static func checkCaptcha(_ code: String) async -> Bool {
        guard let url = school.url("/academic/checkCaptcha.do", query: ["captchaCode": code]) else { return false }
        do {
            // 登录流程的一部分：不重试（验证码跟会话绑定，重发没意义）。
            let (data, _) = try await client.postForm(url, form: ["captchaCode": code], maxRetries: 0)
            let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ok = body == "true"
            AppLogger.shared.log("GUT checkCaptcha: \(ok ? "ok" : "fail")")
            return ok
        } catch {
            AppLogger.shared.log("GUT checkCaptcha error: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 登录

    /// 登录。captcha 为用户输入的验证码（桂工每次都要）。
    static func login(studentId: String, password: String, captcha: String) async -> LoginOutcome {
        AppLogger.shared.log("GUT login attempt: captcha=\(captcha.isEmpty ? "empty" : "provided")")
        guard let url = school.url("/academic/j_acegi_security_check") else {
            return .failure("地址无效")
        }
        // build 67：先预检验证码（旧项目流程）。验证码不对直接失败，不发登录
        // 请求；旧项目 login.dart checking() / dialog.dart check() 都是
        // 先 checkCaptcha、通过了才调 login()。
       let trimmedCaptcha = captcha.trimmingCharacters(in: .whitespacesAndNewlines)
       guard !trimmedCaptcha.isEmpty else { return .failure("请输入验证码") }
        if !captcha.isEmpty {
            let captchaOK = await checkCaptcha(trimmedCaptcha)
            if !captchaOK {
                AppLogger.shared.log("GUT login failure: captcha invalid")
                return .failure("验证码错误，请重新输入")
            }
        }
        do {
            let form = [
                "j_username": studentId,
                "j_password": gutPasswordHash(password),
                "j_captcha": trimmedCaptcha,
            ]
            // 登录 POST 不重试：验证码是一次性的，超时重发会误报验证码错误。
            let (data, response) = try await client.postForm(url, form: form, maxRetries: 0)
            // 成功：302 跳到教务内页（Location 头）。
            // 302 不会自动跟随（NetworkClient 关了重定向），直接读头。
            // build 43：Location 用 contains 不用 ==（专家意见）——不同网关
            // 或首次无 Cookie 时，Tomcat 可能返回完整 URL 或带 ;jsessionid=
            // 后缀，== 会把真成功误判为失败。
            // build 68：放宽成功判定——旧项目只认 /academic/index_new.jsp，
            // 但会话过期后重新验证时，Spring Security 会把登录重定向回过期
            // 前正在访问的页面（saved request，如 currcourse.jsdo），那也是
            // 成功。Russell 2026-11-19 10:12 日志证实：checkCaptcha 已 ok、
            // 凭证无误，登录 POST 回 302 到 currcourse.jsdo，却被旧判定误
            // 报失败。失败只会跳回登录页（login/affairLogin）或回 200 重新
            // 显示登录表单，所以反过来判：302 且 Location 不是登录页即成功。
            let location = response.value(forHTTPHeaderField: "Location") ?? ""
            let lowerLocation = location.lowercased()
            let isLoginPage = lowerLocation.contains("login") || lowerLocation.contains("affairlogin")
            // 登录后被打到维护页/改密码页/错误页也不是成功：之前只排除登录页，
            // 跳维护页也算“登录成功”，然后刷新再失败来回折腾。这里把已知的
            // 非成功落点排除掉；saved request（currcourse.jsdo 等业务页）和
            // index_new.jsp 仍算成功，不影响 build 68 的放宽。
            // 不用 "security"：登录接口本身就是 j_acegi_security_check，
            // 这个词太宽，容易误伤正常落点。
            let blockedKeywords = ["maintain", "weihu", "error.jsp", "/error/", "errorpage", "systemerror",
                                   "modifypassword", "changepassword", "updatepassword", "resetpassword",
                                   "passwordmodify", "pwdmodify", "modify_pwd"]
            let isBlockedPage = blockedKeywords.contains { lowerLocation.contains($0) }
                || (lowerLocation.contains("index.jsp") && !lowerLocation.contains("index_new.jsp"))
            if (response.statusCode == 301 || response.statusCode == 302),
               !location.isEmpty,
               !isLoginPage,
               !isBlockedPage {
                AppLogger.shared.log("GUT login success, location=\(location)")
                return .success
            }
            // 失败：顺手 GET 一次错误页（302 跳回的登录页），读具体失败原因，
            // 精确区分“验证码错误”和“学号或密码错误”（build 43，专家意见）。
            var errorHtml = decodeGUTHTML(data) ?? ""
            if (response.statusCode == 301 || response.statusCode == 302),
               !location.isEmpty,
               let errURL = URL(string: location, relativeTo: url)?.absoluteURL {
                if let (errData, _) = try? await client.get(errURL) {
                    errorHtml = decodeGUTHTML(errData) ?? errorHtml
                }
            }
            AppLogger.shared.log("GUT login failure, location=\(location)")
            if lowerLocation.contains("maintain") || lowerLocation.contains("weihu") {
                return .failure("教务系统维护中，请稍后再试")
            } else if ["modifypassword", "changepassword", "updatepassword", "resetpassword", "passwordmodify", "pwdmodify", "modify_pwd"].contains(where: { lowerLocation.contains($0) }) {
                return .failure("需要先修改密码，请在教务网页处理后再登录")
            } else if errorHtml.contains("验证码错误") || errorHtml.contains("验证码不正确") {
                return .failure("验证码错误，请重新输入")
            } else if errorHtml.contains("密码") || errorHtml.contains("用户") || location.contains("login_error") {
                return .failure("学号或密码错误")
            } else {
                return .failure("登录未通过，请重试")
            }
        } catch let error as NetworkError {
            return .failure(error.errorDescription ?? "网络错误")
        } catch {
            return .failure("未知异常")
        }
    }

    /// 会话是否还有效。
    static func isLoggedIn() async -> Bool {
        guard let url = school.url("/academic/showPersonalInfo.do") else { return false }
        do {
            let (data, response) = try await client.get(url)
            let html = decodeGUTHTML(data, response: response) ?? ""
            if isGUTSessionExpired(response: response, html: html) { return false }
            // 正向特征：个人信息页应含业务词（build 43：旧代码只查不含
            // “请重新登录”，502/空白页也会误判成有效）。
            let ok = html.contains("学号") || html.contains("姓名") || html.contains("个人信息")
            AppLogger.shared.log("GUT isLoggedIn: \(ok)")
            return ok
        } catch {
            return false
        }
    }

    /// 桂工会话过期统一检测（build 43，专家意见）：
    /// 302 到登录页/安全页、或正文含未登录特征、或含跳出框架脚本。
    static func isGUTSessionExpired(response: HTTPURLResponse, html: String) -> Bool {
        if response.statusCode == 301 || response.statusCode == 302 {
            let loc = (response.value(forHTTPHeaderField: "Location") ?? "").lowercased()
            if loc.contains("login") || loc.contains("index.jsp") || loc.contains("security") {
                return true
            }
        }
        return html.contains("请重新登录")
            || html.contains("您尚未登录")
            || html.contains("j_acegi_security_check")
            || html.contains("affairLogin.jsp")
            || html.contains("top.location.href")
    }

    /// build 67：会话过期时桂工返回 302（Location: login.jsp）且正文为空（0 字节）。
    /// NetworkClient 关了重定向跟随，所以直接拿到 302 + 空正文。
    /// 必须先按状态码判会话过期，再解码——否则空正文会先触发解析失败，
    /// 会话过期被误报成“课表解析失败”，刷新也永远修不好
    /// （Russell 2026-11-19 09:14 报的验证码重登无效，日志证实：
    /// 5 次刷新全是 bytes=0 + 课表解析失败）。
    /// fetchSchedule / fetchScores / fetchExams 都在解码前调它。
    private static func throwIfSessionExpired(response: HTTPURLResponse) throws {
        if response.statusCode == 301 || response.statusCode == 302 {
            let loc = (response.value(forHTTPHeaderField: "Location") ?? "").lowercased()
            if loc.contains("login") || loc.contains("index.jsp") || loc.contains("security") {
                throw ScheduleError.sessionExpired
            }
        }
    }

    /// 桂工老正方返回 GBK 编码的 HTML（Flutter 版 getHtml 用 gbk.decode）。
    /// build 43：优先 GB18030（GBK 的超集），除非响应明确声明 utf-8；
    /// 失败再 fallback 到另一种编码（专家意见：旧代码先试 UTF-8，
    /// 小概率 GBK 字节恰好能解成合法 UTF-8 乱码）。
    static func decodeGUTHTML(_ data: Data, response: HTTPURLResponse? = nil) -> String? {
        let gb18030Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let encodingName = (response?.textEncodingName ?? "").lowercased()
        if encodingName.contains("utf-8") || encodingName.contains("utf8") {
            if let s = String(data: data, encoding: .utf8), !s.isEmpty { return s }
            return String(data: data, encoding: gb18030Encoding)
        }
        if let s = String(data: data, encoding: gb18030Encoding), !s.isEmpty { return s }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 课表

    /// 拉课表（HTML 解析）。year 为日历年（如 2026），semester 为 "秋"/"春"。
    /// 会话失效时抛 ScheduleError.sessionExpired。
    static func fetchSchedule(year: Int, semester: String) async throws -> [Course] {
        // build 43：砍掉事前 isLoggedIn() 探针（专家意见）——每次多发一倍
        // 请求且易误判。直接发业务请求，拿响应后检查是否会话过期。
        // 老正方参数：year = 日历年 - 1980，term 秋=3、春=1。
        // 注意：updateTermFromDate 已保证春季传学年起始年（2027 春 → 2026-1980=46）。
        let params = [
            "year": String(year - 1980),
            "term": semester == "秋" ? "3" : "1",
        ]
        guard let url = school.url("/academic/student/currcourse/currcourse.jsdo", query: params) else {
            throw ScheduleError.network("地址无效")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.get(url)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // build 67：先按状态码判会话过期（302 空正文），再解码。
        try throwIfSessionExpired(response: response)
        guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else {
            AppLogger.shared.log("GUT schedule: empty or undecodable response, bytes=\(data.count) status=\(response.statusCode)")
            throw ScheduleError.parseError
        }
        // 会话过期检测：302 到登录页、或正文含未登录特征。
        if isGUTSessionExpired(response: response, html: html) {
            throw ScheduleError.sessionExpired
        }
        AppLogger.shared.log("GUT schedule: bytes=\(data.count), decoded chars=\(html.count)")
        var courses = try parseScheduleHTML(html)
        AppLogger.shared.log("GUT schedule: parsed \(courses.count) courses")
        // build 60：调课/补课（旧项目 getScheduleChanges）——开关开着、学期
        // 已开学、且能从课表页拿到班级课表 id 时，把调课变更应用到课表上。
        // 拿不到 id 或调课接口失败都跳过，不影响原课表显示；每个关口都记
        // 日志（2026-12-01 教训：全程静默时日志里连调课有没有跑过都看不出来）。
        if showScheduleChange {
            if let extracted = extractScheduleId(from: html) {
                let cal = Calendar(identifier: .gregorian)
                let termStarted = cal.startOfDay(for: Date()) >= cal.startOfDay(for: school.effectiveTermStartDate)
                if termStarted {
                    let changes = await fetchScheduleChanges(id: extracted.id, timetableType: extracted.timetableType, year: year, semester: semester, referer: url.absoluteString)
                    AppLogger.shared.log("GUT schedule changes: fetched \(changes.count) changes")
                    if !changes.isEmpty {
                        courses = applyScheduleChanges(changes, to: courses)
                        AppLogger.shared.log("GUT schedule: applied \(changes.count) schedule changes, now \(courses.count) courses")
                    }
                } else {
                    AppLogger.shared.log("GUT schedule changes: skipped, term not started")
                }
            } else {
                AppLogger.shared.log("GUT schedule changes: skipped, schedule id not found")
            }
        }
        return courses
    }

    // MARK: - 调课/课表变更（build 60，按旧项目 getScheduleChanges）

    /// 是否显示调课/补课（旧项目 setting.dart showScheduleChange）。
    /// 旧项目默认隐藏（"0"），原生跟旧项目：默认关，桂工用户在“我的”页打开。
    static var showScheduleChange: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowScheduleChange") }
        set { UserDefaults.standard.set(newValue, forKey: "ShowScheduleChange") }
    }

    /// 一条调课/补课变更：把一门课从旧时段移到新时段。
    /// week 为纯数字周次（如 5）；空字符串表示该侧无课（&nbsp;）。
    struct ScheduleChange {
        let courseName: String
        let teacher: String
        let oldWeek: Int?
        let oldWeekday: Int?
        let oldStartSection: Int
        let oldEndSection: Int
        let newWeek: Int?
        let newWeekday: Int?
        let newStartSection: Int
        let newEndSection: Int
        let newLocation: String
        /// 备注（旧项目 remark 同款）："第X周;星期X;X-X节 - 调课/补课;地点"。
        let remark: String
    }

    /// 从课表页 HTML 里取班级课表 id（旧项目 getSchedule 同款）：
    /// .button[value='班级课表'] 的 onclick 里 "?..." 查询串中的 id。
    /// 拿不到返回 nil，调课直接跳过。
    static func extractScheduleId(from html: String) -> (id: String, timetableType: String?)? {
        // 逐个“班级课表”出现处找：先取它附近 onclick 的完整属性值再解析
        // id（顺带解析链接自带的 timetableType，以它为准）；不行就在附近
        // 找 showTimetable 链接。旧实现用 [^"']*? 抓 onclick，遇到
        // onclick="window.open('...')" 的内层单引号就截断，永远抠不到 id
        // （2026-12-01 日志实锤：skipped, schedule id not found）。原版用
        // DOM 解析器取属性值，不受引号嵌套影响。
        var searchStart = html.startIndex
        var snippetLogged = false
        var foundButton = false
        while let range = html.range(of: "班级课表", range: searchStart..<html.endIndex) {
            foundButton = true
            let start = html.index(range.lowerBound, offsetBy: -1200, limitedBy: html.startIndex) ?? html.startIndex
            let end = html.index(range.upperBound, offsetBy: 1200, limitedBy: html.endIndex) ?? html.endIndex
            let window = String(html[start..<end])
            if let onclick = attributeValue(named: "onclick", in: window),
               let id = queryValue("id", in: onclick) {
                let type = queryValue("timetableType", in: onclick)
                AppLogger.shared.log("GUT schedule changes: id extracted id=\(id) type=\(type ?? "none") onclick=\(String(onclick.prefix(300)))")
                return (id, type)
            }
            if let link = timetableLink(in: window) { return link }
            if !snippetLogged {
                // 全失败时把按钮附近原文打进日志，照真实结构改，不再猜。
                AppLogger.shared.log("GUT schedule changes: button snippet: \(String(window.prefix(600)))")
                snippetLogged = true
            }
            searchStart = range.upperBound
        }
        if !foundButton {
            AppLogger.shared.log("GUT schedule changes: '班级课表' not found in page")
        }
        // 最后兜底：整页找 showTimetable 链接。
        if let link = timetableLink(in: html) {
            AppLogger.shared.log("GUT schedule changes: id from page-wide timetable link")
            return link
        }
        return nil
    }

    /// 取某个 HTML 属性的完整值：按开引号类型抓到同种引号为止，
    /// 内层另一种引号原样保留（等价于 DOM 解析器的属性读取）。
    private static func attributeValue(named name: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "\(name)\\s*=\\s*\"([^\"]*)\"|\(name)\\s*=\\s*'([^']*)'",
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        for group in 1...2 {
            if let r = Range(match.range(at: group), in: text) { return String(text[r]) }
        }
        return nil
    }

    /// 从一段文本（URL/onclick 内容）里取查询参数：先把 &amp; 还原成
    /// &，再取最后一个 ? 之后按 & 拆对。
    private static func queryValue(_ key: String, in text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: "&amp;", with: "&")
        guard let qRange = cleaned.range(of: "?", options: .backwards) else { return nil }
        let query = cleaned[qRange.upperBound...]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == key {
                let value = String(kv[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// 找文本里的 showTimetable 链接，取其中的 id 和（若有）timetableType。
    private static func timetableLink(in text: String) -> (id: String, timetableType: String?)? {
        guard let regex = try? NSRegularExpression(
            pattern: #"showTimetable[^\s"'<>]*"#,
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, options: [], range: range) {
            if let r = Range(match.range, in: text) {
                let link = String(text[r])
                if let id = queryValue("id", in: link) {
                    return (id, queryValue("timetableType", in: link))
                }
            }
        }
        return nil
    }

    /// 拉调课/补课变更（旧项目 getScheduleChanges 同款）。
    /// GET /academic/manager/coursearrange/showTimetable.do
    /// （id、yearid=日历年-1980、termid 秋=3/春=1、sectionType=COMBINE）。
    /// timetableType：优先用按钮链接自带的；没有就 CLASSES、STUDENT
    /// 依次试（原版按数据源在两者间选，写死一个曾让服务器回错误页——
    /// 2026-12-01 日志：2116 字 error page、0 变更）。带 Referer（课表页
    /// 完整 URL）。错误页把正文压平打进日志拿服务器原话；拿到非错误页
    /// 就解析返回（0 条即无调课记录，不再换类型）。全失败返回 []。
    static func fetchScheduleChanges(id: String, timetableType: String?, year: Int, semester: String, referer: String) async -> [ScheduleChange] {
        var typesToTry: [String] = []
        if let timetableType, !timetableType.isEmpty {
            typesToTry.append(timetableType.uppercased())
        }
        for t in ["CLASSES", "STUDENT"] where !typesToTry.contains(t) {
            typesToTry.append(t)
        }
        let termid = semester == "秋" ? "3" : "1"
        for type in typesToTry {
            let params = [
                "id": id,
                "yearid": String(year - 1980),
                "termid": termid,
                "timetableType": type,
                "sectionType": "COMBINE",
            ]
            guard let url = school.url("/academic/manager/coursearrange/showTimetable.do", query: params) else { return [] }
            AppLogger.shared.log("GUT schedule changes request: type=\(type) id=\(id) yearid=\(year - 1980) termid=\(termid)")
            let data: Data
            do {
                (data, _) = try await client.get(url, headers: ["Referer": referer])
            } catch {
                AppLogger.shared.log("GUT schedule changes [\(type)]: network error")
                continue
            }
            guard let html = decodeGUTHTML(data), !html.isEmpty else {
                AppLogger.shared.log("GUT schedule changes [\(type)]: empty response")
                continue
            }
            AppLogger.shared.log("GUT schedule changes [\(type)]: response chars=\(html.count)")
            if isErrorPage(html) {
                let compactBody = html.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                AppLogger.shared.log("GUT schedule changes [\(type)] error page body: \(compactBody)")
                continue
            }
            let changes = parseScheduleChangesHTML(html)
            AppLogger.shared.log("GUT schedule changes [\(type)]: parsed \(changes.count) changes")
            return changes
        }
        return []
    }

    /// 错误页判定（收紧版）：含调课数据表的一定不是错误页；否则只认
    /// 真实标签上的 error 类。旧版裸子串 contains("table.error") 会被
    /// 样式表里的 CSS 规则（如 table.error td {...}）误报。
    private static func isErrorPage(_ html: String) -> Bool {
        if html.contains("infolist_hr") { return false }
        return html.range(of: #"<(table|div|p|span)[^>]*class=["'][^"']*error[^"']*["']"#,
                          options: .regularExpression) != nil
    }

    /// 解析调课页：第 3 张 .infolist_hr 表（下标 2），行是 .infolist_hr_common。
    /// 标准行 17 格：[2]课名 [4]老师 [8]旧周 [9]旧星期 [10]旧节次
    /// [13]新周 [14]新星期 [15]新节次 [16]新地点。
    /// 扩展行 10 格：[1]旧周 [2]旧星期 [3]旧节次 [6]新周 [7]新星期
    /// [8]新节次 [9]新地点，课名/老师沿用上一条标准行。
    static func parseScheduleChangesHTML(_ html: String) -> [ScheduleChange] {
        // 取第 3 张 infolist_hr 表。
        guard let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*class="[^"]*infolist_hr[^"]*"[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        let tables = tableRegex.matches(in: html, options: [], range: range)
        guard tables.count >= 3,
              tables[2].numberOfRanges >= 2,
              let tableRange = Range(tables[2].range(at: 1), in: html) else {
            AppLogger.shared.log("GUT schedule changes parse: infolist tables=\(tables.count)")
            return []
        }
        let tableHTML = String(html[tableRange])
        let rows = trRows(tableHTML)
        var changes: [ScheduleChange] = []
        var course = ""
        var teacher = ""
        var rows17 = 0
        var rows10 = 0
        var rowsOther = 0
        var rejectedSamples: [String] = []
        for rowHTML in rows {
            // 行是数据行还是表头行，按格子数区分（17=标准行，10=扩展行），
            // 表头行是 <th>，tdTexts 取不到格子，自然跳过。
            let texts = tdTexts(rowHTML)
            if texts.count == 17 {
                rows17 += 1
                course = texts[2]
                teacher = texts[4]
                if let c = makeChange(course: course, teacher: teacher,
                                      oldWeek: texts[8], oldWeekday: texts[9], oldPeriods: texts[10],
                                      newWeek: texts[13], newWeekday: texts[14], newPeriods: texts[15],
                                      newLocation: texts[16]) {
                    changes.append(c)
                } else if rejectedSamples.count < 3 {
                    rejectedSamples.append(String(texts.joined(separator: "|").prefix(200)))
                }
            } else if texts.count == 10 {
                rows10 += 1
                if let c = makeChange(course: course, teacher: teacher,
                                      oldWeek: texts[1], oldWeekday: texts[2], oldPeriods: texts[3],
                                      newWeek: texts[6], newWeekday: texts[7], newPeriods: texts[8],
                                      newLocation: texts[9]) {
                    changes.append(c)
                } else if rejectedSamples.count < 3 {
                    rejectedSamples.append(String(texts.joined(separator: "|").prefix(200)))
                }
            } else if !texts.isEmpty {
                rowsOther += 1
            }
        }
        if changes.isEmpty {
            AppLogger.shared.log("GUT schedule changes parse: rows17=\(rows17) rows10=\(rows10) rowsOther=\(rowsOther), 0 changes")
            for sample in rejectedSamples {
                AppLogger.shared.log("GUT schedule changes parse: rejected row: \(sample)")
            }
        }
        return changes
    }

    /// 由一行调课数据拼 ScheduleChange。周次含“第/周”或纯数字都解析；
    /// &nbsp;/空表示该侧无课。旧新两侧都无课的行不要。
    private static func makeChange(course: String, teacher: String,
                                   oldWeek: String, oldWeekday: String, oldPeriods: String,
                                   newWeek: String, newWeekday: String, newPeriods: String,
                                   newLocation: String) -> ScheduleChange? {
        guard !course.isEmpty else { return nil }
        let oldW = parseWeekNumber(oldWeek)
        let newW = parseWeekNumber(newWeek)
        guard oldW != nil || newW != nil else { return nil }
        let oldPeriod = parsePeriods(oldPeriods)
        let newPeriod = parsePeriods(newPeriods)
        let oldWd = oldW == nil ? nil : weekdayNumber(from: oldWeekday)
        let newWd = newW == nil ? nil : weekdayNumber(from: newWeekday)
        let location = (newLocation.isEmpty || newLocation.contains("nbsp")) ? "未知" : newLocation
        let remarkWeek = newW.map { "第\($0)周" } ?? (oldW.map { "第\($0)周" } ?? "")
        let remark = "\(remarkWeek);\(newWeekday);\(newPeriods) - 调课/补课;\(location)"
        return ScheduleChange(
            courseName: course,
            teacher: teacher,
            oldWeek: oldW,
            oldWeekday: oldWd,
            oldStartSection: oldPeriod.0,
            oldEndSection: oldPeriod.1,
            newWeek: newW,
            newWeekday: newWd,
            newStartSection: newPeriod.0,
            newEndSection: newPeriod.1,
            newLocation: location,
            remark: remark
        )
    }

    /// 周次文本转数字："5"、"第5周" 都行；&nbsp;/空返回 nil。
    private static func parseWeekNumber(_ text: String) -> Int? {
        let digits = text.filter { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    /// 从文本里按顺序提取全部整数（"1-2"、"1,2"、"1、2"、"第1-2节" 都行）。
    private static func extractInts(_ text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\d+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            Range(match.range, in: text).flatMap { Int(text[$0]) }
        }
    }

    /// 节次文本转 [开始, 结束]："1-2"、"1,2"、"第1-2节" 都行；解析失败返回 (0, 0)。
    private static func parsePeriods(_ text: String) -> (Int, Int) {
        let parts = extractInts(text)
        guard let first = parts.first, let last = parts.last else { return (0, 0) }
        return (first, last)
    }

    /// 课名归一化（比对用）：去掉全部空白。老师不参与比对——课表页和
    /// 调课页的老师写法最容易不一致（多人/职称/空格），旧版精确比对
    /// 老师正是“调课走了旧课还在”的主因之一。
    private static func normalizeCourseName(_ name: String) -> String {
        name.filter { !$0.isWhitespace }
    }

    /// 把调课变更应用到课表上：旧时段删课、新时段加一条（带“调课/补课”备注）。
    /// 删除定位用混合策略（原版 GlutAssistant 是格子模型、纯按位置清格子；
    /// 列表模型补一层课名优先）：
    /// 1. 先圈候选：星期相同、周次含旧周、节次有重叠的课；
    /// 2. 候选里有课名（去空格）对得上的，只删它（时段交叠两门课时删对的）；
    /// 3. 都对不上就按位置删候选全部，并记 positional 日志；
    /// 4. 候选为空记 no course at old slot 日志，方便定位数据对不上。
    /// 节次只重叠一部分时拆条：那一周从原条摘掉，未被调走的节次段
    /// （调课范围之前/之后）单独成条、只保留在那一周，不误伤同周其他节次。
    static func applyScheduleChanges(_ changes: [ScheduleChange], to courses: [Course]) -> [Course] {
        var result = courses
        for change in changes {
            // 删旧时段。
            if let oldWeek = change.oldWeek,
               let oldWeekday = change.oldWeekday,
               change.oldStartSection >= 1 {
                let candidates = result.indices.filter { i in
                    let c = result[i]
                    return c.weekday == oldWeekday
                        && c.weeks.contains(oldWeek)
                        && c.startSection <= change.oldEndSection
                        && c.endSection >= change.oldStartSection
                }
                if candidates.isEmpty {
                    AppLogger.shared.log("GUT schedule change: no course at old slot week=\(oldWeek) weekday=\(oldWeekday) sections=\(change.oldStartSection)-\(change.oldEndSection) for '\(change.courseName)'")
                } else {
                    let targetName = normalizeCourseName(change.courseName)
                    let nameMatched = candidates.filter { normalizeCourseName(result[$0].name) == targetName }
                    let targets = nameMatched.isEmpty ? candidates : nameMatched
                    let mode = nameMatched.isEmpty ? "positional" : "name match"
                    // 从后往前替换，下标不失效。
                    for i in targets.reversed() {
                        let course = result[i]
                        AppLogger.shared.log("GUT schedule change: removed '\(course.name)' week=\(oldWeek) weekday=\(oldWeekday) sections=\(change.oldStartSection)-\(change.oldEndSection) (\(mode))")
                        var replacement: [Course] = []
                        // 原条去掉那一周（其他周次整条保留）。
                        let restWeeks = course.weeks.filter { $0 != oldWeek }
                        if !restWeeks.isEmpty {
                            replacement.append(Course(name: course.name, teacher: course.teacher, location: course.location,
                                                      weekday: course.weekday, startSection: course.startSection,
                                                      endSection: course.endSection, weeks: restWeeks, extra: course.extra))
                        }
                        // 未被调走的节次段只在那一周保留。
                        let overlapStart = max(course.startSection, change.oldStartSection)
                        let overlapEnd = min(course.endSection, change.oldEndSection)
                        if course.startSection < overlapStart {
                            replacement.append(Course(name: course.name, teacher: course.teacher, location: course.location,
                                                      weekday: course.weekday, startSection: course.startSection,
                                                      endSection: overlapStart - 1, weeks: [oldWeek], extra: course.extra))
                        }
                        if overlapEnd < course.endSection {
                            replacement.append(Course(name: course.name, teacher: course.teacher, location: course.location,
                                                      weekday: course.weekday, startSection: overlapEnd + 1,
                                                      endSection: course.endSection, weeks: [oldWeek], extra: course.extra))
                        }
                        result.replaceSubrange(i...i, with: replacement)
                    }
                }
            }
            // 加新时段。先去重：教务的 currcourse 基础课表可能已经下发了
            // 调入的新课（本例第 15 周新课在调课链跑通前就已显示），基础
            // 课表里已有同名（去空格）、同星期、含那一周、节次重叠的课
            // 就跳过，别造重复课。
            if let newWeek = change.newWeek,
               let newWeekday = change.newWeekday,
               change.newStartSection >= 1 {
                let targetName = normalizeCourseName(change.courseName)
                let alreadyExists = result.contains { existing in
                    existing.weekday == newWeekday
                        && existing.weeks.contains(newWeek)
                        && existing.startSection <= change.newEndSection
                        && existing.endSection >= change.newStartSection
                        && normalizeCourseName(existing.name) == targetName
                }
                if alreadyExists {
                    AppLogger.shared.log("GUT schedule change: skipped duplicate add '\(change.courseName)' week=\(newWeek) weekday=\(newWeekday) sections=\(change.newStartSection)-\(change.newEndSection) (already in base schedule)")
                } else {
                    result.append(Course(name: change.courseName, teacher: change.teacher,
                                         location: change.newLocation, weekday: newWeekday,
                                         startSection: change.newStartSection, endSection: change.newEndSection,
                                         weeks: [newWeek], extra: change.remark))
                    AppLogger.shared.log("GUT schedule change: added '\(change.courseName)' week=\(newWeek) weekday=\(newWeekday) sections=\(change.newStartSection)-\(change.newEndSection)")
                }
            }
        }
        return result
    }

    // MARK: - 课表 HTML 解析

    /// 解析桂工课表页。外层每行 .infolist_common：td[2]=课程名、
    /// td[3]=老师；内嵌 table.none 的每行：周次区间、星期、节次区间、地点。
    /// 用正则提取（无内置 HTML 解析器）。结构以 Flutter 版为准。
    /// 页面特征白名单校验（build 43，专家意见）：会话过期、欠费、未完成
    /// 评教被拦截时，服务器返回的 200 HTML 里根本没有课表特征。
    /// 此时若返回 []，上层会误以为“本周没课”并把本地缓存清空！
    /// 必须含课表页表头特征才解析，否则抛 parseError。
    static func parseScheduleHTML(_ html: String) throws -> [Course] {
        let hasScheduleFeatures = html.contains("infolist_common")
            || html.contains("infolist_tab")
            || (html.contains("课程") && html.contains("周次"))
        guard hasScheduleFeatures else {
            AppLogger.shared.log("GUT parse: page lacks schedule features (expired or blocked?)")
            throw ScheduleError.parseError
        }
        var courses: [Course] = []
        // 外层行：从 <tr ... infolist_common ...> 到内嵌 </table> 后的 </tr>。
        // 分组 1=内嵌表之前的 td，2=内嵌表体，3=内嵌表之后的 td。
       let rowStartPattern = #"<tr[^>]*infolist_common[^>]*>"#
       guard let rowStartRegex = try? NSRegularExpression(pattern: rowStartPattern, options: [.caseInsensitive]) else { return [] }
       let range = NSRange(html.startIndex..., in: html)
       let starts = rowStartRegex.matches(in: html, options: [], range: range).compactMap { Range($0.range, in: html) }
       AppLogger.shared.log("GUT parse: infolist rows matched=\(starts.count)")
       for i in starts.indices {
           let sliceStart = starts[i].upperBound
           let sliceEnd = (i + 1 < starts.count) ? starts[i + 1].lowerBound : html.endIndex
           let rowContent = String(html[sliceStart..<sliceEnd])
            guard let innerRegex = try? NSRegularExpression(pattern: #"<table[^>]*class="[^"]*none[^"]*"[^>]*>([\s\S]*?)</table>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]), let innerMatch = innerRegex.firstMatch(in: rowContent, options: [], range: NSRange(rowContent.startIndex..., in: rowContent)), let tableFullRange = Range(innerMatch.range(at: 0), in: rowContent), let innerRange = Range(innerMatch.range(at: 1), in: rowContent) else { continue }
            let outerHTML = String(rowContent[..<tableFullRange.lowerBound]); let innerHTML = String(rowContent[innerRange])

            // 外层 td 文本（去标签、去空白）。td[2]=课程名，td[3]=老师。
            let outerCells = tdTexts(outerHTML)
            guard outerCells.count > 3 else { continue }
            let name = outerCells[2]
            let teacher = outerCells[3]
            guard !name.isEmpty else { continue }

            // 内嵌表每行：4 个 td（周次区间、星期、节次区间、地点）。
            let innerRows = trRows(innerHTML)
            for rowHTML in innerRows {
                var cells = tdTexts(rowHTML)
                guard cells.count >= 4 else { continue }
                // Flutter 版：去掉 第/节/周 字符。
                for i in 0..<3 { cells[i] = cells[i].replacingOccurrences(of: "[第节周]", with: "", options: .regularExpression) }
                // 含 nbsp 的空行跳过。
                if (cells[1] + cells[2]).contains("nbsp") { continue }
                let weekInterval = cells[0]
                let weekText = cells[1]
                let lessonInterval = cells[2]
                var location = cells[3]
                if location.isEmpty || location.contains("nbsp") { location = "未知" }
                guard let weekday = weekdayNumber(from: weekText) else { continue }
                // 节次可能是 "1-2"、"1,2"、"1 - 2"：按顺序提取整数取首尾，
                // 只按 "-" 拆会把逗号形式整段丢掉。
                let lessons = extractInts(lessonInterval)
                guard !lessons.isEmpty else { continue }
                let startSection = lessons[0]
                let endSection = lessons.last ?? startSection
                guard startSection >= 1, endSection >= startSection else { continue }

                let parsed = parseWeekList(weekInterval)
                let weeks = expandWeeks(parsed, rawInterval: weekInterval)
                guard !weeks.isEmpty else { continue }

                courses.append(Course(
                    name: name,
                    teacher: teacher,
                    location: location,
                    weekday: weekday,
                    startSection: startSection,
                    endSection: endSection,
                    weeks: weeks
                ))
            }
        }
        return courses
    }

    /// 提取一段 HTML 里所有 <td> 的去标签文本。
    private static func tdTexts(_ html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<td[^>]*>([\s\S]*?)</td>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, options: [], range: range).compactMap { match in
            guard match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: html) else { return nil }
            return stripTags(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// 提取一段 HTML 里所有 <tr> 的内容。
    private static func trRows(_ html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<tr[^>]*>([\s\S]*?)</tr>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, options: [], range: range).compactMap { match in
            guard match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: html) else { return nil }
            return String(html[r])
        }
    }

    /// 去掉 HTML 标签和 &nbsp;。
    private static func stripTags(_ s: String) -> String {
        let noTags = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return noTags.replacingOccurrences(of: "&nbsp;", with: "")
    }

    // MARK: - 成绩

    /// 查成绩（全部学年学期：year/term 留空）。列与 Flutter 版一致：
    /// td[2]=课程号、td[3]=课程名、td[4]=老师、td[5]=成绩、td[6]=绩点、
    /// td[7]=学分、td[9]=含“免考”时成绩记“合格”、td[11]=课程类别。
    static func fetchScores(year: Int? = nil, term: String? = nil) async throws -> [CourseScore] {
        // build 43：砍掉事前 isLoggedIn() 探针，直接发业务请求，拿响应后检查。
        // build 53：year/term 为筛选（nil = 全部）。
        // build 58：按旧项目（已验证）——year 传日历年-1980（如 2026→46），
        // term 秋=3、春=1（ScoreView.termCode 负责映射）。之前直接传日历年是错的。
        let form = [
            "year": year.map { String($0 - 1980) } ?? "",
            "term": term ?? "",
            "prop": "",
            "groupName": "",
            "para": "0",
            "sortColumn": "",
            "Submit": "查询",
        ]
        guard let url = school.url("/academic/manager/score/studentOwnScore.do") else {
            throw ScheduleError.network("地址无效")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.postForm(url, form: form)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // build 67：先按状态码判会话过期（302 空正文），再解码。
        try throwIfSessionExpired(response: response)
        guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else {
            throw ScheduleError.parseError
        }
        if isGUTSessionExpired(response: response, html: html) {
            throw ScheduleError.sessionExpired
        }
        if html.contains("提示信息") {
            throw ScheduleError.network("请重试")
        }
        let scores = try parseScoresHTML(html)
        AppLogger.shared.log("GUT scores: parsed \(scores.count) items")
        return scores
    }

    /// 解析桂工成绩页：取 class=datalist 的表，跳过表头行。
    /// build 43：先校验 datalist 存在性（不含且无“没有成绩”提示时抛
    /// parseError，而不是静默返回 []）；列数放宽到 8 列以上。
    static func parseScoresHTML(_ html: String) throws -> [CourseScore] {
        var scores: [CourseScore] = []
        guard html.contains("datalist") else {
            if html.contains("没有成绩") || html.contains("暂无成绩") {
                return []
            }
            throw ScheduleError.parseError
        }
        guard let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*datalist[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
            let tableMatch = tableRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            tableMatch.numberOfRanges >= 2,
            let tableRange = Range(tableMatch.range(at: 1), in: html) else { throw ScheduleError.parseError }
        let tableHTML = String(html[tableRange])
        let rows = trRows(tableHTML)
        // 第 0 行是表头，从第 1 行开始。
        for rowHTML in rows.dropFirst() {
            let cells = tdTexts(rowHTML)
            guard cells.count >= 8 else { continue }
            var rawScore = cells[5]
            if cells.count > 9 && cells[9].contains("免考") { rawScore = "合格" }
            let score = Double(levelToNumber(rawScore)) ?? 0
            scores.append(CourseScore(
                courseCode: cells[2],
                courseName: cells[3],
                teacher: cells[4],
                score: score,
                rawScore: rawScore,
                gradePoint: Double(cells[6]) ?? 0,
                credit: Double(cells[7]) ?? 0,
                courseCategory: cells.count > 11 ? cells[11] : ""
            ))
        }
        return scores
    }

    // MARK: - 考试

    /// 查考试安排（build 43 新增，专家给的老正方接口）。
    /// 查考试安排（build 58 按旧项目 getExams 重写，旧项目已验证）。
    /// POST /academic/manager/examstu/studentQueryAllExam.do（无 body）。
    /// 之前 build 43 的 GET + 按表头定位列与旧项目不符，改回旧项目写法。
    static func fetchExams() async throws -> [ExamItem] {
        guard let url = school.url("/academic/manager/examstu/studentQueryAllExam.do") else {
            throw ScheduleError.network("地址无效")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.post(url, body: nil)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // build 67：先按状态码判会话过期（302 空正文），再解码。
        try throwIfSessionExpired(response: response)
        guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else {
            throw ScheduleError.customParseError("考试数据解析失败")
        }
        if isGUTSessionExpired(response: response, html: html) {
            throw ScheduleError.sessionExpired
        }
        let exams = try parseExamsHTML(html)
        AppLogger.shared.log("GUT exams: parsed \(exams.count) items")
        return exams
    }

    /// 解析桂工考试页（旧项目 getExams）：datalist 表，跳过表头，固定列号：
    /// [1]=课程名、[2]=考试时间、[3]=考场（取最后一段，如 "雁山 5-101" → "5-101"）。
    static func parseExamsHTML(_ html: String) throws -> [ExamItem] {
        if html.contains("请重新登录") || html.contains("您尚未登录") || html.contains("j_acegi_security_check") || html.contains("affairLogin.jsp") || html.contains("top.location.href") { throw ScheduleError.sessionExpired }
        guard let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*datalist[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
            let tableMatch = tableRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            tableMatch.numberOfRanges >= 2,
            let tableRange = Range(tableMatch.range(at: 1), in: html) else {
            if html.contains("没有考试") || html.contains("暂无考试") {
                return []
            }
            throw ScheduleError.customParseError("考试数据解析失败")
        }
        let tableHTML = String(html[tableRange])
        let rows = trRows(tableHTML)
        guard !rows.isEmpty else { return [] }
        var exams: [ExamItem] = []
        for rowHTML in rows.dropFirst() {
            let cells = tdTexts(rowHTML)
            guard cells.count > 3 else { continue }
            let name = cells[1]
            guard !name.isEmpty else { continue }
            let timeRange = cells[2]
            let location = cells[3].split(separator: " ").last.map(String.init) ?? cells[3]
            exams.append(ExamItem(
                courseName: name,
                time: timeRange.isEmpty ? "时间待定" : timeRange,
                location: location.isEmpty ? "地点待定" : location,
                seatNumber: "",
                examName: "",
                campus: "",
                isPast: examIsPast(timeRange: timeRange)
            ))
        }
        return exams
    }

    /// 旧项目逻辑：考试时间形如 "2026-01-05 08:00--10:00"，取结束时间，过了即已考。
    private static func examIsPast(timeRange: String) -> Bool {
        // 考试时间格式不统一："2026-01-05 08:00--10:00"、单横线、波浪线、
        // 斜杠日期、只有开始时间都可能出现。按正则提取日期和全部时刻，
        // 取最后一个时刻为结束时间（只有一个就用它），过了即已考；
        // 提取不到日期或时刻就当待考。
        guard let dateRegex = try? NSRegularExpression(pattern: #"(\d{4})[-/](\d{1,2})[-/](\d{1,2})"#),
              let timeRegex = try? NSRegularExpression(pattern: #"(\d{1,2}):(\d{2})"#) else { return false }
        let range = NSRange(timeRange.startIndex..., in: timeRange)
        guard let dm = dateRegex.firstMatch(in: timeRange, options: [], range: range),
              dm.numberOfRanges >= 4,
              let yR = Range(dm.range(at: 1), in: timeRange),
              let moR = Range(dm.range(at: 2), in: timeRange),
              let dR = Range(dm.range(at: 3), in: timeRange),
              let year = Int(timeRange[yR]), let month = Int(timeRange[moR]), let day = Int(timeRange[dR]) else { return false }
        let timeMatches = timeRegex.matches(in: timeRange, options: [], range: range)
        guard let last = timeMatches.last, last.numberOfRanges >= 3,
              let hR = Range(last.range(at: 1), in: timeRange),
              let miR = Range(last.range(at: 2), in: timeRange),
              let hour = Int(timeRange[hR]), let minute = Int(timeRange[miR]) else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        guard let endTime = cal.date(from: comps) else { return false }
        return Date() > endTime
    }

    // MARK: - 教学计划

    /// 查教学计划（build 58 新增，按旧项目 getTeachingPlan，旧项目已验证）。
    /// 两步：先 GET studentSelfSchedule.jsdo，取 table.broken_tab 最后一个链接里的
    /// studentId/classId；再 GET studentScheduleShowByTerm.do?z=z&studentId=&classId=。
    static func fetchTeachingPlan() async throws -> GUTTeachingPlan {
        guard let listURL = school.url("/academic/manager/studyschedule/studentSelfSchedule.jsdo") else {
            throw ScheduleError.network("地址无效")
        }
        let listData: Data
        let listResponse: HTTPURLResponse
        do {
            (listData, listResponse) = try await client.get(listURL)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // 先按状态码判会话过期（302 空正文），再解码——和课表/成绩/考试同款，
        // 否则空正文先触发 parseError，自动重登永远触发不了。
        try throwIfSessionExpired(response: listResponse)
        guard let listHTML = decodeGUTHTML(listData, response: listResponse), !listHTML.isEmpty else {
            throw ScheduleError.parseError
        }
        if isGUTSessionExpired(response: listResponse, html: listHTML) {
            throw ScheduleError.sessionExpired
        }
        guard let ids = teachingPlanIDs(from: listHTML) else {
            throw ScheduleError.parseError
        }
        guard let planURL = school.url(
            "/academic/manager/studyschedule/studentScheduleShowByTerm.do",
            query: ["z": "z", "studentId": ids.studentId, "classId": ids.classId]
        ) else {
            throw ScheduleError.network("地址无效")
        }
        let planData: Data
        let planResponse: HTTPURLResponse
        do {
            (planData, planResponse) = try await client.get(planURL)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        try throwIfSessionExpired(response: planResponse)
        guard let planHTML = decodeGUTHTML(planData, response: planResponse), !planHTML.isEmpty else {
            throw ScheduleError.parseError
        }
        if isGUTSessionExpired(response: planResponse, html: planHTML) {
            throw ScheduleError.sessionExpired
        }
        let plan = try parseTeachingPlanHTML(planHTML)
        AppLogger.shared.log("GUT teaching plan: \(plan.semesters.count) semesters, \(plan.totalCourseCount) courses")
        return plan
    }

    /// 从 studentSelfSchedule 页取 studentId/classId：
    /// table.broken_tab 里最后一个 <a> 的 href 查询参数（旧项目做法）。
    private static func teachingPlanIDs(from html: String) -> (studentId: String, classId: String)? {
        guard let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*broken_tab[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
            let tableMatch = tableRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            tableMatch.numberOfRanges >= 2,
            let tableRange = Range(tableMatch.range(at: 1), in: html) else { return nil }
        let tableHTML = String(html[tableRange])
        guard let hrefRegex = try? NSRegularExpression(
            pattern: #"href="([^"]+)""#,
            options: [.caseInsensitive]) else { return nil }
        let matches = hrefRegex.matches(in: tableHTML, options: [], range: NSRange(tableHTML.startIndex..., in: tableHTML))
        guard let last = matches.last, last.numberOfRanges >= 2,
              let hrefRange = Range(last.range(at: 1), in: tableHTML) else { return nil }
        let href = String(tableHTML[hrefRange])
        guard let queryStart = href.firstIndex(of: "?") else { return nil }
        let query = String(href[href.index(after: queryStart)...])
        var studentId: String?
        var classId: String?
        for pair in query.replacingOccurrences(of: "&amp;", with: "&").split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            if kv[0] == "studentId" { studentId = String(kv[1]) }
            if kv[0] == "classId" { classId = String(kv[1]) }
        }
        guard let studentId, let classId, !studentId.isEmpty, !classId.isEmpty else { return nil }
        return (studentId, classId)
    }

    /// 解析教学计划页（旧项目 getTeachingPlan 的 next 部分）。
    static func parseTeachingPlanHTML(_ html: String) throws -> GUTTeachingPlan {
        // 通过/未通过/未知计数：img.no_output 的图片名。
        let failCount = countOccurrences(html, "course_failed.png") + countOccurrences(html, "course_failed_reelect.png")
        let passCount = countOccurrences(html, "course_pass.png") + countOccurrences(html, "course_pass_reelect.png")
        let unknownCount = countOccurrences(html, "course_unknown_pass.png")
        // 院系/专业/年级/层次：取 datalist 表里“恰好 4 格”的最后一行
        // （旧项目取 table.datalist tr:last-child 的前 4 格；课程行是 6 格，不会误取）。
        var department = "", major = "", educationalLevel = ""
        var grade = 0
        if let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*datalist[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(html.startIndex..., in: html)
            for tableMatch in tableRegex.matches(in: html, options: [], range: range) {
                guard tableMatch.numberOfRanges >= 2,
                      let tableRange = Range(tableMatch.range(at: 1), in: html) else { continue }
                let tableHTML = String(html[tableRange])
                guard let lastRow = trRows(tableHTML).last else { continue }
                let cells = tdTexts(lastRow)
                guard cells.count == 4 else { continue }
                department = cells[0]
                major = cells[1]
                grade = Int(cells[2].filter { $0.isNumber }) ?? 0
                educationalLevel = cells[3]
                break
            }
        }
        // 课程：table.datalist.output_ctx 的行；单格含“学年”即新学期。
        var semesters: [[GUTPlanCourse]] = []
        var totalCourseCount = 0, totalExamCount = 0, totalMajorCourseCount = 0
        if let tableRegex = try? NSRegularExpression(
            pattern: #"<table[^>]*datalist[^>]*output_ctx[^>]*>([\s\S]*?)</table>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
            let tableMatch = tableRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            tableMatch.numberOfRanges >= 2,
            let tableRange = Range(tableMatch.range(at: 1), in: html) {
            let tableHTML = String(html[tableRange])
            for rowHTML in trRows(tableHTML) {
                let cells = tdTexts(rowHTML)
                if cells.count == 1, cells[0].contains("学年") {
                    semesters.append([])
                    continue
                }
                guard cells.count > 5 else { continue }
                totalCourseCount += 1
                if cells[2].contains("考试") { totalExamCount += 1 }
                if cells[5].contains("专业") { totalMajorCourseCount += 1 }
                if semesters.isEmpty { semesters.append([]) }
                semesters[semesters.count - 1].append(GUTPlanCourse(
                    code: cells[0], name: cells[1], assessmentType: cells[2],
                    credit: cells[3], hours: cells[4].hasSuffix(".0") ? String(cells[4].dropLast(2)) : cells[4],
                    category: cells[5]
                ))
            }
        }
        guard !semesters.isEmpty else { throw ScheduleError.parseError }
        // 学制 = 学期数 / 2 向上取整（旧项目：(semesterCount / 2).ceil()）。
        let schoolingLength = (semesters.count + 1) / 2
        return GUTTeachingPlan(
            department: department, major: major, grade: grade,
            educationalLevel: educationalLevel, schoolingLength: schoolingLength,
            semesters: semesters, passCount: passCount, failCount: failCount,
            unknownCount: unknownCount, totalCourseCount: totalCourseCount,
            totalExamCount: totalExamCount, totalMajorCourseCount: totalMajorCourseCount
        )
    }

    /// 统计一段文本里某个子串出现次数。
    private static func countOccurrences(_ text: String, _ needle: String) -> Int {
        var count = 0
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: needle, range: searchRange) {
            count += 1
            searchRange = range.upperBound..<text.endIndex
        }
        return count
    }

    // MARK: - 空教室

    /// 取教学楼下拉选项（build 58 新增，按旧项目 getFreeClassrooms 日模式，旧项目已验证）。
    /// POST 空教室日查询（默认参数），解析 #buildingid 的 option（跳过“请选择”）。
    static func fetchClassroomBuildings() async throws -> [GUTClassroomBuilding] {
        let form = [
            "aid": "1",
            "buildingid": "-1",
            "room": "-1",
            "whichweek": "-1",
            "week": "-1",
            "Submit": "确 定",
        ]
        guard let url = school.url("/academic/teacher/teachresource/roomschedulequery.jsdo") else {
            throw ScheduleError.network("地址无效")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.postForm(url, form: form)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // 先按状态码判会话过期（302 空正文），再解码（和课表/成绩/考试同款）。
        try throwIfSessionExpired(response: response)
        guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else {
            throw ScheduleError.parseError
        }
        if isGUTSessionExpired(response: response, html: html) {
            throw ScheduleError.sessionExpired
        }
        guard let selectRegex = try? NSRegularExpression(
            pattern: #"<select[^>]*id="buildingid"[^>]*>([\s\S]*?)</select>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
            let selectMatch = selectRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            selectMatch.numberOfRanges >= 2,
            let selectRange = Range(selectMatch.range(at: 1), in: html) else {
            throw ScheduleError.parseError
        }
        let selectHTML = String(html[selectRange])
        guard let optionRegex = try? NSRegularExpression(
            pattern: #"<option[^>]*value="([^"]*)"[^>]*>([^<]*)</option>"#,
            options: [.caseInsensitive]) else { return [] }
        let range = NSRange(selectHTML.startIndex..., in: selectHTML)
        var buildings: [GUTClassroomBuilding] = []
        for match in optionRegex.matches(in: selectHTML, options: [], range: range) {
            guard match.numberOfRanges >= 3,
                  let idRange = Range(match.range(at: 1), in: selectHTML),
                  let nameRange = Range(match.range(at: 2), in: selectHTML) else { continue }
            let id = String(selectHTML[idRange])
            let name = String(selectHTML[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if id == "-1" || name.isEmpty { continue }
            buildings.append(GUTClassroomBuilding(buildingId: id, name: name))
        }
        return buildings
    }

    /// 按教学楼/周次/星期查空教室（旧项目 getFreeClassrooms 周模式）。
    static func fetchFreeClassrooms(building: String, week: String, dayOfWeek: String) async throws -> [GUTClassroom] {
        let form = [
            "aid": "1",
            "buildingid": building,
            "room": "-1",
            "whichweek": week,
            "week": dayOfWeek,
            "Submit": "确 定",
        ]
        guard let url = school.url("/academic/teacher/teachresource/roomschedule_week.jsdo") else {
            throw ScheduleError.network("地址无效")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.postForm(url, form: form)
        } catch let error as NetworkError {
            throw ScheduleError.network(error.errorDescription ?? "网络错误")
        }
        // 先按状态码判会话过期（302 空正文），再解码（和课表/成绩/考试同款）。
        try throwIfSessionExpired(response: response)
        guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else {
            throw ScheduleError.parseError
        }
        if isGUTSessionExpired(response: response, html: html) {
            throw ScheduleError.sessionExpired
        }
        let rooms = try parseFreeClassroomsHTML(html)
        AppLogger.shared.log("GUT free classrooms: parsed \(rooms.count) rooms")
        return rooms
    }

    /// 解析空教室周模式页（旧项目 getFreeClassrooms 周模式）：
    /// 每行 tr.infolist_common，[0]=教室号、[1]=座位数、[3]=考试座位数、[5]=类型；
    /// 嵌套表第二行 11 格，含 &nbsp; 即该节空闲。
    static func parseFreeClassroomsHTML(_ html: String) throws -> [GUTClassroom] {
       guard let rowStartRegex = try? NSRegularExpression(pattern: #"<tr[^>]*infolist_common[^>]*>"#, options: [.caseInsensitive]) else { return [] }
       let range = NSRange(html.startIndex..., in: html)
       let starts = rowStartRegex.matches(in: html, options: [], range: range).compactMap { Range($0.range, in: html) }
       var rooms: [GUTClassroom] = []
       for i in starts.indices {
           let sliceStart = starts[i].upperBound
           let sliceEnd = (i + 1 < starts.count) ? starts[i + 1].lowerBound : html.endIndex
           let rowHTML = String(html[sliceStart..<sliceEnd])
           // 嵌套表单独解析占用；行里去掉嵌套表后再取外层格子。
            let nestedTable = firstMatch(in: rowHTML, pattern: #"<table[\s\S]*?</table>"#) ?? ""
            let rowWithoutTable = nestedTable.isEmpty ? rowHTML : rowHTML.replacingOccurrences(of: nestedTable, with: "")
            let cells = tdTexts(rowWithoutTable)
            guard cells.count > 5 else { continue }
            let roomNumber = cells[0]
            guard !roomNumber.isEmpty else { continue }
            let occupancy = parseClassroomOccupancy(nestedTable)
            let freeCount = occupancy.filter { $0 }.count
            rooms.append(GUTClassroom(
                roomNumber: roomNumber,
                seatCount: Int(cells[1]) ?? 0,
                examSeatCount: Int(cells[3]) ?? 0,
                type: cells[5],
                occupancy: occupancy,
                isAllDayFree: freeCount == 11
            ))
        }
        return rooms
    }

    /// 嵌套表第二行 11 格：含 &nbsp; 即该节空闲（旧项目 isFree 判断）。
    private static func parseClassroomOccupancy(_ tableHTML: String) -> [Bool] {
        guard !tableHTML.isEmpty else { return [] }
        let rows = trRows(tableHTML)
        guard rows.count >= 2 else { return [] }
        guard let tdRegex = try? NSRegularExpression(
            pattern: #"<td[^>]*>([\s\S]*?)</td>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let rowHTML = rows[1]
        let range = NSRange(rowHTML.startIndex..., in: rowHTML)
        return tdRegex.matches(in: rowHTML, options: [], range: range).compactMap { match in
            guard match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: rowHTML) else { return nil }
            return String(rowHTML[r]).contains("&nbsp;")
        }
    }

    /// 取一段 HTML 里第一个匹配的整段（用于嵌套表）。
    private static func firstMatch(in html: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
              match.numberOfRanges >= 1,
              let r = Range(match.range(at: 0), in: html) else { return nil }
        return String(html[r])
    }

    // MARK: - 学生姓名

    /// 取学生姓名（build 59 新增，按旧项目 getStudentName，旧项目已验证）。
    /// 旧项目在登录后调 getStudentName：GET 学生信息页，
    /// 取 [name="realname"] 的父节点文本。失败返回 nil（不抛错，名字只是点缀）。
    static func fetchStudentName() async -> String? {
        guard let url = school.url("/academic/student/studentinfo/studentInfoModifyIndex.do", query: ["frombase": "0", "wantTag": "0"]) else {
            return nil
        }
        do {
            let (data, response) = try await client.get(url)
            // 302 空正文 = 会话过期（和课表/成绩/考试同款预判）：姓名是尽力而为，
            // 直接返回 nil，不拿空正文去解码误判。
            if response.statusCode == 301 || response.statusCode == 302 { return nil }
            guard let html = decodeGUTHTML(data, response: response), !html.isEmpty else { return nil }
            if isGUTSessionExpired(response: response, html: html) { return nil }
            return parseStudentNameHTML(html)
        } catch {
            return nil
        }
    }

    /// 解析学生信息页取姓名（旧项目：[name="realname"] 的父节点文本）。
    static func parseStudentNameHTML(_ html: String) -> String? {
        // 策略一：含 name="realname" 的 <td>，去标签取文本（即父节点文本）。
        if let tdRegex = try? NSRegularExpression(
            pattern: #"<td[^>]*>([\s\S]*?)</td>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(html.startIndex..., in: html)
            for match in tdRegex.matches(in: html, options: [], range: range) {
                guard match.numberOfRanges >= 2,
                      let r = Range(match.range(at: 1), in: html) else { continue }
                let cellHTML = String(html[r])
                guard cellHTML.contains("realname") else { continue }
                let text = stripTags(cellHTML).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        // 策略二：input 的 value 属性。
        if let inputRegex = try? NSRegularExpression(
            pattern: #"<[^>]*name\s*=\s*"realname"[^>]*value\s*=\s*"([^"]*)""#,
            options: [.caseInsensitive]),
            let match = inputRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            match.numberOfRanges >= 2,
            let r = Range(match.range(at: 1), in: html) {
            let value = String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        // 策略三：name="realname" 元素自身的直接文本。
        if let textRegex = try? NSRegularExpression(
            pattern: #"<[^>]*name\s*=\s*"realname"[^>]*>([^<]*)"#,
            options: [.caseInsensitive]),
            let match = textRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
            match.numberOfRanges >= 2,
            let r = Range(match.range(at: 1), in: html) {
            let text = String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }
}
