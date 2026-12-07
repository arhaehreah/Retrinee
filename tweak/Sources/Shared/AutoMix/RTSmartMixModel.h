#pragma once

#include "RTMixPlanner.h"

#ifdef __cplusplus
extern "C" {
#endif

#define RT_SMART_MIX_MODEL_MIN_SCORE 0.65

typedef struct {
    bool eligible;
    double score;
    double durationSeconds;
} RTSmartMixPrediction;

RTSmartMixPrediction RTSmartMixModelPredict(const RTMixPlan *plan, RTRAutoMixStyle style);

#ifdef __cplusplus
}
#endif
