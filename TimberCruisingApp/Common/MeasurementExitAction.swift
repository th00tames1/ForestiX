/// Presentation policy only: the caller supplies the screen's existing save
/// eligibility. This never makes a measurement eligible or changes its data.
public enum MeasurementExitAction: Equatable {
    case waitForSave, confirmDiscard, leave

    public init(isBusy: Bool, hasUnsavedResult: Bool) {
        if isBusy { self = .waitForSave }
        else { self = hasUnsavedResult ? .confirmDiscard : .leave }
    }
}
