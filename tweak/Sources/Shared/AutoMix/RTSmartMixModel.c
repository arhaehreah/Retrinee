#include "RTSmartMixModel.h"

#include <math.h>

static double modelClamp(double value, double minimum, double maximum) {
    return fmax(minimum, fmin(maximum, value));
}

static double scorePlan(const RTMixPlan *plan, RTRAutoMixStyle style) {
    double tolerance = RTMixPlanSmartRemixTempoTolerance(style);
    if (!isfinite(plan->analysisConfidence) || !isfinite(plan->loudnessDifferenceLU) ||
        !isfinite(plan->transitionEnergy)) return 0.0;
    double tempoMatch = modelClamp(1.0 - plan->tempoDifferenceRatio / tolerance, 0.0, 1.0);
    double harmonicMatch = plan->keyDistance == 0.0 ? 1.0 : 0.75;
    double energyMatch = modelClamp(1.0 - plan->energyDifference / 0.25, 0.0, 1.0);
    double analysisConfidence = modelClamp(plan->analysisConfidence, 0.0, 1.0);
    double loudnessMatch = modelClamp(1.0 - fabs(plan->loudnessDifferenceLU) / 12.0, 0.0, 1.0);

    double logit = -1.5 +
        1.25 * tempoMatch +
        1.15 * harmonicMatch +
        0.95 * energyMatch +
        0.80 * analysisConfidence +
        0.65 * loudnessMatch;
    double logisticScore = 1.0 / (1.0 + exp(-logit));
    return logisticScore * (0.65 + 0.35 * analysisConfidence);
}

static double smartPickDuration(const RTMixPlan *plan, double score) {
    if (score < 0.78 || plan->mixTempoBPM <= 90.0 || plan->transitionEnergy < 0.40)
        return 16.0;
    if (score >= 0.88 && plan->mixTempoBPM >= 120.0 && plan->transitionEnergy >= 0.70)
        return 12.0;
    return 14.0;
}

RTSmartMixPrediction RTSmartMixModelPredict(const RTMixPlan *plan, RTRAutoMixStyle style) {
    RTSmartMixPrediction prediction = {0};
    double tolerance = RTMixPlanSmartRemixTempoTolerance(style);
    if (!RTMixPlanIsSmartRemixCompatibleWithTolerance(plan, tolerance)) return prediction;

    prediction.score = scorePlan(plan, style);
    prediction.eligible = prediction.score >= RT_SMART_MIX_MODEL_MIN_SCORE;
    if (!prediction.eligible) return prediction;
    prediction.durationSeconds = style == RTRAutoMixStyleSmartPick
        ? smartPickDuration(plan, prediction.score)
        : RTMixPlanSmartRemixDuration(plan, style);
    return prediction;
}
