import Foundation
import Observation

// MARK: Office snacks

/// What a label says for one serving. Nil is unknown, never zero.
struct SnackNutrition: Codable, Hashable {
    var calories: Double?
    var protein: Double?
    var carbs: Double?
    var sugar: Double?
    var fat: Double?
    var fiber: Double?
    var sodiumMg: Double?
    var caffeineMg: Double?

    var isEmpty: Bool { [calories, protein, carbs, sugar, fat, fiber, sodiumMg, caffeineMg].allSatisfy { $0 == nil } }

    /// "190 cal · 12 g protein".
    var line: String? {
        var parts: [String] = []
        if let calories { parts.append("\(Int(calories.rounded())) cal") }
        if let protein { parts.append("\(SnackNutrition.grams(protein)) protein") }
        if parts.isEmpty, let sugar { parts.append("\(SnackNutrition.grams(sugar)) sugar") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func grams(_ value: Double) -> String {
        value < 10 && value != value.rounded() ? String(format: "%.1f g", value) : "\(Int(value.rounded())) g"
    }
}

/// A snack or drink from the office, known by the code scanned off it. Logging it
/// logs its diet food, which carries the FODMAP rating worked out from its ingredients.
struct OfficeSnack: Identifiable, Hashable {
    /// What the scanner read: a UPC/EAN, or a QR code's text.
    var code: String
    var name: String
    var brand: String?
    var serving: String?
    var nutrition = SnackNutrition()
    var ingredients: String?
    var isDrink = false
    /// Where the details came from: label, lookup (the model's knowledge), openfoodfacts or manual.
    var source = "manual"
    /// The diet food a scan logs.
    var foodID: String?
    var createdAt = Date.now

    var id: String { code }
}

/// The office snacks, kept in the phone's database (diet_snacks, synced to the wall).
@MainActor
@Observable
final class OfficeSnacks {
    static let shared = OfficeSnacks()

    /// By name.
    private(set) var snacks: [OfficeSnack] = []

    private var db: LocalDB? { Demo.isOn ? nil : LocalDB.shared }

    init() { load() }

    func load() {
        guard let db else { return }
        snacks = db.query("select * from diet_snacks order by name collate nocase").compactMap { r in
            guard let code = r["code"] as? String, let name = r["name"] as? String else { return nil }
            let nutrition = (r["nutrition"] as? String).flatMap { try? JSONDecoder().decode(SnackNutrition.self, from: Data($0.utf8)) }
            return OfficeSnack(code: code, name: name, brand: r["brand"] as? String, serving: r["serving"] as? String,
                               nutrition: nutrition ?? SnackNutrition(), ingredients: r["ingredients"] as? String,
                               isDrink: (r["drink"] as? Int ?? 0) != 0, source: r["source"] as? String ?? "manual",
                               foodID: r["food_id"] as? String, createdAt: LocalDB.date(r["created_at"] as? String) ?? .now)
        }
    }

    /// The snack with this code, or else this name (an agent may send either).
    func find(_ codeOrName: String) -> OfficeSnack? {
        let key = codeOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let byCode = snacks.first(where: { $0.code == key }) { return byCode }
        if let gtin = SnackLookup.gtin(key), let byCode = snacks.first(where: { SnackLookup.gtin($0.code) == gtin }) { return byCode }
        return snacks.first { $0.name.caseInsensitiveCompare(key) == .orderedSame }
    }

    /// The diet food a scan of it logs, made (and rated) if it isn't yet.
    func food(for snack: OfficeSnack) -> DietFood {
        let diet = DietStore.shared
        if let id = snack.foodID, let food = diet.food(id), food.name.caseInsensitiveCompare(snack.name) == .orderedSame { return food }
        return diet.addCustomFood(snack.name)
    }

    /// Saves a snack (new, or replacing the one with its code) and gives its diet food the rating.
    @discardableResult
    func save(_ snack: OfficeSnack, rating: SnackRating?) -> OfficeSnack {
        var snack = snack
        snack.name = snack.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let food = food(for: snack)
        snack.foodID = food.id
        if let rating, food.id.hasPrefix("custom:") {
            DietStore.shared.setRating(food, level: rating.level, groups: rating.groups, tip: rating.tip)
        }
        snacks.removeAll { $0.code == snack.code }
        snacks.append(snack)
        snacks.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let nutrition = snack.nutrition.isEmpty ? nil : (try? JSONEncoder().encode(snack.nutrition)).flatMap { String(data: $0, encoding: .utf8) }
        let now = LocalDB.iso(.now)
        db?.run("""
            insert into diet_snacks (code, name, brand, serving, food_id, nutrition, ingredients, drink, source, created_at, updated_at)
            values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            on conflict (code) do update set name = excluded.name, brand = excluded.brand, serving = excluded.serving,
              food_id = excluded.food_id, nutrition = excluded.nutrition, ingredients = excluded.ingredients,
              drink = excluded.drink, source = excluded.source, updated_at = excluded.updated_at
            """, [snack.code, snack.name, snack.brand, snack.serving, snack.foodID, nutrition, snack.ingredients,
                  snack.isDrink ? 1 : 0, snack.source, LocalDB.iso(snack.createdAt), now])
        return snack
    }

    func delete(_ snack: OfficeSnack) {
        snacks.removeAll { $0.code == snack.code }
        db?.run("delete from diet_snacks where code = ?", [snack.code])
    }

    /// A meal of just this snack, for the card to confirm.
    func meal(of snack: OfficeSnack, at date: Date = .now) -> MealRead {
        MealRead(slot: .snack, at: date, names: [food(for: snack).name])
    }
}

// MARK: Finding out what a snack is

/// A snack's FODMAP rating, from its ingredients.
struct SnackRating: Equatable {
    var level: FodmapLevel
    var groups: [FodmapGroup]
    var tip: String?
}

/// What reading a label or looking a product up found.
struct SnackDetails: Equatable {
    var name: String?
    var brand: String?
    var serving: String?
    var nutrition = SnackNutrition()
    var ingredients: String?
    var isDrink: Bool?
    var rating: SnackRating?
    var source: String
}

/// Fills in a new office snack: Open Food Facts by barcode (free, real label data),
/// a photo of the nutrition label (read on the phone, then a model), or the model's
/// own knowledge of the product. The model also rates its ingredients for FODMAPs.
enum SnackLookup {
    /// Claude Haiku through the Pi's AI Gateway relay: careful with label numbers and knows most brands.
    static let model = "anthropic/claude-haiku-5.5"

    enum Failure: LocalizedError {
        case unreachable, unreadable, unknown
        var errorDescription: String? {
            switch self {
            case .unreachable: "Couldn't reach the Pi to read it. Check that you're on the tailnet."
            case .unreadable: "Couldn't read any text in that photo. Try again closer to the label."
            case .unknown: "Couldn't find that product. Type its name and try again, or photograph the label."
            }
        }
    }

    /// The GTIN in a scanned code: a UPC/EAN as is, or the one in a GS1 Digital Link QR code.
    static func gtin(_ code: String) -> String? {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.range(of: "^[0-9]{8}$|^[0-9]{12,14}$", options: .regularExpression) != nil { return text }
        if let range = text.range(of: "/01/([0-9]{8,14})", options: .regularExpression) {
            return String(text[range].dropFirst(4))
        }
        return nil
    }

    // MARK: Open Food Facts

    /// The product's label from Open Food Facts, rated by the model. Nil when it isn't there.
    static func openFoodFacts(_ code: String, api: APIClient) async throws -> SnackDetails? {
        guard let gtin = gtin(code),
              let url = URL(string: "https://world.openfoodfacts.org/api/v2/product/\(gtin).json?fields=product_name,brands,serving_size,quantity,nutriments,ingredients_text_en,ingredients_text,categories_tags")
        else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("ArmstrongHub-iOS/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["status"] as? Int == 1, let product = object["product"] as? [String: Any],
              let name = (product["product_name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
        else { return nil }

        let n = product["nutriments"] as? [String: Any] ?? [:]
        let serving = (product["serving_size"] as? String)?.nilIfBlank
        // Per serving when the label gives one, else per 100 g.
        let per = serving != nil && n["energy-kcal_serving"] != nil ? "_serving" : "_100g"
        func value(_ key: String) -> Double? { LocalHub.number(n[key + per]) ?? (n[key + per] as? String).flatMap(Double.init) }
        var nutrition = SnackNutrition(calories: value("energy-kcal"), protein: value("proteins"), carbs: value("carbohydrates"),
                                       sugar: value("sugars"), fat: value("fat"), fiber: value("fiber"),
                                       sodiumMg: value("sodium").map { $0 * 1000 }, caffeineMg: value("caffeine").map { $0 * 1000 })
        nutrition.calories = nutrition.calories.map { $0.rounded() }
        let ingredients = ((product["ingredients_text_en"] as? String)?.nilIfBlank ?? (product["ingredients_text"] as? String)?.nilIfBlank)
        let brand = (product["brands"] as? String)?.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
        let drink = (product["categories_tags"] as? [String])?.contains { $0.contains("beverages") || $0.contains("drinks") }

        var details = SnackDetails(name: name, brand: brand, serving: serving ?? "100 g", nutrition: nutrition,
                                   ingredients: ingredients, isDrink: drink, source: "openfoodfacts")
        // The model rates what's in it (and tidies the name); the label numbers stay Open Food Facts'.
        let text = ["Product: \(name)", brand.map { "Brand: \($0)" }, ingredients.map { "Ingredients: \($0)" }].compactMap { $0 }
        if let rated = try? await ask(.label(text), api: api) {
            details.rating = rated.rating
            if let tidy = rated.name { details.name = tidy }
        }
        return details
    }

    // MARK: The model

    private enum Ask {
        case label([String])
        case product(name: String, brand: String?)

        var isLabel: Bool { if case .label = self { true } else { false } }
    }

    /// Reads the text on photos of a package (the front, the nutrition facts, the ingredients).
    static func read(label rows: [String], api: APIClient) async throws -> SnackDetails {
        guard !rows.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.unreadable }
        var details = try await ask(.label(rows), api: api)
        details.source = "label"
        return details
    }

    /// What the model knows about a product by name, when there's no label to read.
    static func lookUp(name: String, brand: String?, api: APIClient) async throws -> SnackDetails {
        var details = try await ask(.product(name: name, brand: brand), api: api)
        guard details.name != nil || !details.nutrition.isEmpty else { throw Failure.unknown }
        details.source = "lookup"
        return details
    }

    private static func ask(_ what: Ask, api: APIClient) async throws -> SnackDetails {
        let task: String
        switch what {
        case let .label(rows):
            task = """
            Below is text read off a packaged snack or drink (its front, nutrition facts panel and ingredients), \
            as rows top to bottom. Fill in what the label says, per serving. Leave out what it doesn't show.

            Label:
            \(rows.joined(separator: "\n").prefix(6000))
            """
        case let .product(name, brand):
            task = """
            Fill in the nutrition facts per serving and the ingredients of this packaged snack or drink, from what \
            you know of the product as sold in the US: \(brand.map { "\($0) " } ?? "")\(name). If you don't know \
            the exact product, use the typical values for it. If you can't tell what it is at all, leave everything empty.
            """
        }
        let prompt = """
        You keep a snack list for someone on the Monash low-FODMAP diet.

        \(task)

        - name: the product's short name as people say it, e.g. "RXBAR Chocolate Sea Salt", "LaCroix Pamplemousse".
        - numbers: grams, except calories (kcal) and sodium and caffeine (mg). Use null for unknown, never guess 0.
        - fodmap: low, moderate or high at one serving, from the ingredients. High-FODMAP ingredients include \
        chicory root, inulin, honey, agave, apple or pear juice, high-fructose corn syrup, dates, cashews, pistachios, \
        milk, whey concentrate, garlic, onion, wheat flour, sorbitol, mannitol, xylitol, maltitol and isomalt. \
        When unsure, moderate.
        - groups: the FODMAP groups behind a moderate or high rating (fructans, gos, lactose, fructose, sorbitol, \
        mannitol); empty when low.
        - tip: one short sentence naming the ingredients that decided the rating.
        """
        let number: [String: Any] = ["type": ["number", "null"]]
        let text: [String: Any] = ["type": ["string", "null"]]
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false,
            "required": ["name", "brand", "serving", "calories", "protein", "carbs", "sugar", "fat", "fiber", "sodium_mg",
                         "caffeine_mg", "ingredients", "drink", "fodmap", "groups", "tip"],
            "properties": [
                "name": text, "brand": text, "serving": ["type": ["string", "null"], "description": "e.g. 1 bar (52 g)"],
                "calories": number, "protein": number, "carbs": number, "sugar": number, "fat": number, "fiber": number,
                "sodium_mg": number, "caffeine_mg": number, "ingredients": text, "drink": ["type": "boolean"],
                "fodmap": ["type": "string", "enum": ["low", "moderate", "high"]],
                "groups": ["type": "array", "items": ["type": "string", "enum": FodmapGroup.allCases.map(\.rawValue)]],
                "tip": ["type": "string"],
            ],
        ]
        let body: [String: Any] = [
            "model": model, "messages": [["role": "user", "content": prompt]], "output": schema, "tags": ["diet", "snacks", "iphone"],
        ]
        let template = api.request("/api/mobile/llm", method: "POST", timeout: 90)
        guard let (data, http) = try? await LocalHub.forward(template, body: body, timeout: 90), http.statusCode == 200,
              let o = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["object"] as? [String: Any]
        else { throw Failure.unreachable }

        func num(_ key: String) -> Double? { LocalHub.number(o[key]).flatMap { $0 >= 0 ? $0 : nil } }
        func str(_ key: String) -> String? { (o[key] as? String)?.nilIfBlank }
        let level = (o["fodmap"] as? String).flatMap(FodmapLevel.init(rawValue:)) ?? .moderate
        let tip = str("tip").map { $0 + (what.isLabel ? "" : " Estimated, so check the label.") }
        return SnackDetails(
            name: str("name"), brand: str("brand"), serving: str("serving"),
            nutrition: SnackNutrition(calories: num("calories"), protein: num("protein"), carbs: num("carbs"), sugar: num("sugar"),
                                      fat: num("fat"), fiber: num("fiber"), sodiumMg: num("sodium_mg"), caffeineMg: num("caffeine_mg")),
            ingredients: str("ingredients"), isDrink: o["drink"] as? Bool,
            rating: SnackRating(level: level, groups: (o["groups"] as? [String] ?? []).compactMap(FodmapGroup.init(rawValue:)), tip: tip),
            source: "lookup")
    }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
