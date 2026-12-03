module stats
    implicit none
contains
    pure function mean(x) result(m)
        real(8), intent(in) :: x(:)
        real(8) :: m
        m = sum(x) / size(x)
    end function mean
end module stats
