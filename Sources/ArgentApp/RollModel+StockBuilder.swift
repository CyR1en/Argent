import ArgentCore
import ArgentRoll
import Foundation

struct StockBuilderPresentation: Identifiable {
    let id = UUID()
    let stockID: String?
    let name: String
    let spec: CustomStockSpec
    let frame: Frame?

    init(stockID: String? = nil, name: String = "", spec: CustomStockSpec = .init(), frame: Frame?) {
        self.stockID = stockID
        self.name = name
        self.spec = spec
        self.frame = frame
    }
}

extension RollModel {
    var canShowStockBuilder: Bool {
        !isSheetShown && userStockStore != nil && !isQuitting
    }

    /// The stock the Stock Builder is open on, whichever way it was asked for: by its own commands (`stockBuilder`), or from
    /// Save Look's Bake as Stock and the library's Edit, which hand a recipe on from their sheet (`PresetPresentation.builder`).
    /// The builder takes the workspace and the inspector's column rather than a sheet (`StockBuilderStage`), and the rest of
    /// the window waits for it as for one (`isSheetShown`).
    var activeStockBuilder: StockBuilderPresentation? {
        if let stockBuilder { return stockBuilder }
        if case .builder(let presentation) = presetPresentation { return presentation }
        return nil
    }

    func closeStockBuilder() {
        stockBuilder = nil
        if case .builder = presetPresentation { presetPresentation = nil }
    }

    /// Keeps `stockBuilderSession` the session of the stock the builder is open on: a new one for each recipe it is asked
    /// for, and none once it closes, so nothing of a stock that was not saved is left.
    func syncStockBuilderSession() {
        guard let presentation = activeStockBuilder, let store = userStockStore else {
            if stockBuilderSession != nil { stockBuilderSession = nil }
            return
        }
        if stockBuilderSession?.id != presentation.id {
            stockBuilderSession = StockBuilderSession(model: self, store: store, presentation: presentation)
        }
    }

    func showStockBuilder(from stock: Stock? = nil) {
        guard canShowStockBuilder else { return }
        stockBuilder = .init(name: stock.map { "\($0.displayName) Custom" } ?? "",
                             spec: stock.map(CustomStockSpec.init(derivedFrom:)) ?? .init(),
                             frame: shownFrame ?? selectedFrame)
    }

    func editCustomStock(_ stock: Stock) {
        guard canShowStockBuilder else { return }
        do { stockBuilder = try stockRecipe(for: stock) }
        catch { message = "Could not open the stock recipe: \(error)" }
    }

    func stockRecipe(for stock: Stock) throws -> StockBuilderPresentation {
        guard stock.isUserStock, stock.hasSpec, let data = userStockStore?.specData(for: stock.id) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let spec = try JSONDecoder().decode(CustomStockSpec.self, from: data)
        return .init(stockID: stock.id, name: stock.displayName, spec: spec, frame: shownFrame ?? selectedFrame)
    }

    func canBakeFrameAsStock(_ frame: Frame) -> Bool {
        canShowStockBuilder && canMakeBakedStock(from: frame)
    }

    func bakeFrameAsStock(_ frame: Frame) {
        guard canBakeFrameAsStock(frame) else { return }
        do {
            stockBuilder = try bakedStock(from: frame)
        } catch {
            message = "Could not bake this frame: \(error)"
        }
    }

    func canMakeBakedStock(from frame: Frame) -> Bool {
        userStockStore != nil && canSavePreset(from: frame) && stock(for: frame) != nil
    }

    func bakePresetAsStock(from frame: Frame, name: String, canisterColor: [Float]?) throws {
        guard case .save(let source) = presetPresentation, source == frame else { return }
        presetPresentation = .builder(try bakedStock(from: frame, name: name, canisterColor: canisterColor))
    }

    private func bakedStock(from frame: Frame, name: String? = nil, canisterColor: [Float]? = nil) throws -> StockBuilderPresentation {
        guard canMakeBakedStock(from: frame), let stock = stock(for: frame) else { throw CocoaError(.featureUnsupported) }
        var render = settings(for: frame, stock: stockIndex(for: frame))
        // Keep rating and fixed filtration; each frame supplies its own automatic print aim.
        render.labBalance = controls(for: frame).settings(for: stock).labBalance
        if stock.monochrome == nil, !render.manual.adjustments.balance.isNeutral {
            render.labBalance += render.manual.adjustments.balance.paperStops
        }
        var spec = try CustomStockSpec(baking: stock, settings: render)
        if let canisterColor { spec.canisterColor = canisterColor }
        return .init(name: name ?? "\(stock.displayName) Custom", spec: spec, frame: frame)
    }
}
