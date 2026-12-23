import Foundation
import SwiftUI
import SwiftData

final class MealService: ObservableObject {
    static let shared = MealService()

    @Published private(set) var recipes: [Recipe] = SampleRecipes.all
    @Published private(set) var favorites: [FavoriteRecipe] = []
    private var modelContext: ModelContext?

    private init() {}

    @MainActor
    func setModelContext(_ context: ModelContext) {
        self.modelContext = context
        loadFavorites()
    }

    var favoriteRecipeIDs: Set<String> {
        Set(favorites.map { $0.recipeID })
    }

    @MainActor
    func isFavorite(recipe: Recipe) -> Bool {
        favoriteRecipeIDs.contains(recipe.id.uuidString)
    }

    @MainActor
    func toggleFavorite(recipe: Recipe) {
        guard let context = modelContext else { return }

        do {
            if isFavorite(recipe: recipe) {
                if let favorite = favorites.first(where: { $0.recipeID == recipe.id.uuidString }) {
                    try BackupIdentityRegistry.shared.deleteTracked(favorite, from: context)
                    favorites.removeAll { $0.id == favorite.id }
                }
            } else {
                let favorite = FavoriteRecipe(recipeID: recipe.id.uuidString)
                try BackupIdentityRegistry.shared.insertNative(favorite, into: context)
                favorites.append(favorite)
            }
        } catch {
            BackupIdentityRegistry.shared.report(error)
            return
        }

        do {
            try context.save()
        } catch {
            BackupIdentityRegistry.shared.report(error)
        }
    }

    @MainActor
    private func loadFavorites() {
        guard let context = modelContext else { return }
        let descriptor = FetchDescriptor<FavoriteRecipe>()
        do {
            favorites = try context.fetch(descriptor)
        } catch {
            BackupIdentityRegistry.shared.report(error)
            favorites = []
        }
    }

    func recipe(for id: String) -> Recipe? {
        recipes.first { $0.id.uuidString == id }
    }

    func randomRecipe() -> Recipe? {
        recipes.randomElement()
    }

    func randomRecipe(excluding category: MealCategory? = nil) -> Recipe? {
        let pool: [Recipe]
        if let category {
            pool = recipes.filter { $0.category != category }
        } else {
            pool = recipes
        }
        return pool.randomElement()
    }

    func suggestedRecipes(for date: Date = Date()) -> [Recipe] {
        let calendar = Calendar.current
        let weekday = calendar.component(.weekday, from: date)
        let isWeekend = weekday == 1 || weekday == 7

        let pool: [Recipe]
        if isWeekend {
            pool = recipes.filter { $0.category == .weekend }
        } else {
            pool = recipes.filter { $0.category == .express || $0.category == .gourmand }
        }

        return pool.isEmpty ? recipes : pool
    }

    func suggestRecipe(for date: Date = Date(), excluding excludedID: UUID? = nil) -> Recipe? {
        let candidates = suggestedRecipes(for: date)
        if let excludedID {
            let filtered = candidates.filter { $0.id != excludedID }
            if !filtered.isEmpty {
                return filtered.randomElement()
            }
        }
        return candidates.randomElement()
    }

    @MainActor
    func favoriteRecipes() -> [Recipe] {
        favorites.compactMap { recipe(for: $0.recipeID) }
    }
}
