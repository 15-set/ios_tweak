static double k27Ratio(double visible,double small,double large,double radius) {
    if (!(small>0 && large>small && visible>0)) return 0;
    double t=(visible-small)/(large-small);
    t=t<0?0:(t>1?1:t);
    double closed=radius/60.0, opened=radius*2.9/large;
    if (opened>.42) opened=.42;
    double ratio=(1-t)*closed+t*opened;
    return ratio<0?0:(ratio>.5?.5:ratio);
}

static double k29Scale(int closing,double measured,double pref) {
    if (closing && measured>=.299 && measured<=1.501) return measured;
    return pref>=.299 && pref<=1.501 ? pref : 1.0;
}
