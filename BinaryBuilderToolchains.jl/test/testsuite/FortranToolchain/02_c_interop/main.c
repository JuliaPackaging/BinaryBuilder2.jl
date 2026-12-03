#include <stdio.h>

double fdot(int n, const double *x, const double *y);
double cscale(void) { return 2.0; }

int main(void) {
    double x[3] = {1.0, 2.0, 3.0};
    double y[3] = {4.0, 5.0, 6.0};
    printf("%.1f\n", fdot(3, x, y));
    return 0;
}
