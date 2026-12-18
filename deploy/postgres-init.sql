-- The vault keeps its own database so a dump of core's data holds no
-- sealed secrets, and core's role cannot read the vault's tables.
CREATE DATABASE vault;
CREATE DATABASE hub;
