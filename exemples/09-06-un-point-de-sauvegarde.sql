-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
truncate table dbo.Essai;
begin tran;
insert dbo.Essai values (1);
save tran etape;
insert dbo.Essai values (2);
rollback tran etape;         -- annule la seconde insertion seulement
select @@trancount as Ouvertes;
commit;
select Id from dbo.Essai;
GO
