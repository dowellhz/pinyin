#pragma once

#ifdef QP_INPUT_PROBE
void QPStartInputProbe(void);
void QPCountInputStage(NSString *stage);
#define QP_COUNT(stage) QPCountInputStage(@#stage)
#else
#define QP_COUNT(stage) ((void)0)
#endif
