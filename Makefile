prog=	git-annex-about \
	git-annex-commit \
	git-annex-commit-editmsg \
	git-annex-directoryimport \
	git-annex-hash-object \
	git-annex-index \
	git-annex-ls-files \
	git-annex-silent
man1=	git-annex-hash-object.1.gz \
	git-annex-index.1.gz
prefix=	/usr/local
mandir=	${prefix}/share/man

all: ${prog} ${man1}

.SUFFIXES: .pl .py .sh

.pl:
	cp $< $@
	chmod +x $@

.py:
	cp $< $@
	chmod +x $@

.sh:
	cp $< $@
	chmod +x $@

git-annex-hash-object.1.gz: git-annex-hash-object.1
	gzip -9c git-annex-hash-object.1 > $@
git-annex-index.1.gz: git-annex-index.1
	gzip -9c git-annex-index.1 > $@

clean:
	rm ${prog}

install: ${prog} ${man1}
	install -m 755 -d ${prefix}/bin
	install -m 755 git-annex-about ${prefix}/bin/
	install -m 755 git-annex-commit ${prefix}/bin/
	install -m 755 git-annex-commit-editmsg ${prefix}/bin/
	install -m 755 git-annex-directoryimport ${prefix}/bin/
	install -m 755 git-annex-hash-object ${prefix}/bin/
	install -m 755 git-annex-index ${prefix}/bin/
	install -m 755 git-annex-ls-files ${prefix}/bin/
	install -m 755 git-annex-silent ${prefix}/bin/
	install -m 755 -d ${mandir}/man1/
	install -m 644 git-annex-hash-object.1.gz ${mandir}/man1
	install -m 644 git-annex-index.1.gz ${mandir}/man1

lint:
	mandoc -T lint git-annex-hash-object.1

termux-fix-shebang:
	termux-fix-shebang ${prog}

.PHONY: all clean install lint termux-fix-shebang
