-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
truncate table dbo.Essai;
GO
set xact_abort on;
begin tran;
insert dbo.Essai values (1);
insert dbo.Essai values (1);
insert dbo.Essai values (2);
commit;
GO
select count(*) as LignesValidees from dbo.Essai;
GO
