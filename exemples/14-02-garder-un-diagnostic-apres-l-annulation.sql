-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @diag table(Etape varchar(30));
create table #diag(Etape varchar(30));
begin tran;
insert @diag values ('avant erreur');
insert #diag values ('avant erreur');
rollback;
select (select count(*) from @diag) as VariableTable,
       (select count(*) from #diag) as TableTemporaire;
GO
