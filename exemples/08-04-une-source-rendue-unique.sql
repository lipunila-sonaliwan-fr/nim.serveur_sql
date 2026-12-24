-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Suivi;
create table dbo.Suivi(ClientId int primary key, Derniere datetime null);
insert dbo.Suivi(ClientId) values (101), (102), (103);
update s set Derniere = o.Jour
from dbo.Suivi s
join (select ClientId, max(Jour) as Jour from dbo.Commande group by ClientId) o
     on o.ClientId = s.ClientId;
select ClientId, Derniere from dbo.Suivi order by ClientId;
GO
