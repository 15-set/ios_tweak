#include <stdbool.h>
static bool allowD(bool busy,int windows){return !busy && windows==1;}
// phase 2 is entered only on the keyboard show notification.
static bool shouldYieldD(int phase,bool done,bool upper){return phase==2 && !done && upper;}
