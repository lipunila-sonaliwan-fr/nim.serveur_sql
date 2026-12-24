-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Reclamation;
create table dbo.Reclamation(
    ReclamationId int primary key, ClientId varchar(10), Motif varchar(50));
select c.name as Colonne, count(distinct t.name) as Types,
       string_agg(object_name(c.object_id) + ' : ' + t.name, ', ')
           within group (order by object_name(c.object_id)) as Detail
from sys.columns c
join sys.types t on t.user_type_id = c.user_type_id
join sys.tables b on b.object_id = c.object_id
group by c.name
having count(distinct t.name) > 1;
GO
