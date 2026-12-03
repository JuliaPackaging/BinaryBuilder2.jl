program cpp
    implicit none
#ifdef GREETING
    write(*, '(a)') GREETING
#else
    write(*, '(a)') "GREETING undefined"
#endif
end program cpp
