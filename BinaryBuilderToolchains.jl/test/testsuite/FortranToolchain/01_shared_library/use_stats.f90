program use_stats
    use stats, only: mean
    implicit none
    write(*, '(f4.1)') mean([1d0, 2d0, 3d0, 6d0])
end program use_stats
