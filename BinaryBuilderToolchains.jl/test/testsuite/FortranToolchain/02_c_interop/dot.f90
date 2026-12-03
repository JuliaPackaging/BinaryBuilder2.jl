! Called from C; calls back into C for the scaling factor
function fdot(n, x, y) bind(c, name="fdot") result(d)
    use iso_c_binding, only: c_int, c_double
    implicit none
    interface
        function cscale() bind(c, name="cscale") result(s)
            import :: c_double
            real(c_double) :: s
        end function cscale
    end interface
    integer(c_int), value, intent(in) :: n
    real(c_double), intent(in) :: x(n), y(n)
    real(c_double) :: d
    d = cscale() * dot_product(x, y)
end function fdot
