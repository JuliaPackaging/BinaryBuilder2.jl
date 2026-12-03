C and Fortran calling each other through `bind(c)`, as in mixed projects such as OpenBLAS.
The program is linked twice: by `$FC`, and by `$CC` with `-lgfortran`, the way C projects
link Fortran objects.
