.PHONY: bundle install clean

PACK     := swp-complete
OBJECT.d := object
PACK.d   := ${OBJECT.d}/.vim/pack/${PACK}/start/${PACK}
BUNDLE   := ${PACK}.tar

bundle: clean
	mkdir -p ${PACK.d}/debug
	cp -r autoload plugin bin ${PACK.d}/
	tar -C ${OBJECT.d} -c .vim/ -f ${BUNDLE}

install: bundle
	tar -x -f ${BUNDLE} --dereference -C ~/

clean:
	-rm -rf ${OBJECT.d}/
	-rm -f ${BUNDLE}
