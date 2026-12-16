# Included after src/Makefile by mayhem/build.sh to read the build's own variables
# (object list, final compiler flags, link libraries): make -f Makefile -f print-var.mk print-VAR
print-%:
	@echo '$($*)'
