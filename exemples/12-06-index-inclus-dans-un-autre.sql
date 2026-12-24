-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop index if exists IX_Commande_Double on dbo.Commande;
create index IX_Commande_Double on dbo.Commande(ClientId);
with k as (
    select i.object_id, i.index_id, i.name,
           (select string_agg(cast(c.column_id as varchar(9)), ',')
                   within group (order by c.key_ordinal)
            from sys.index_columns c
            where c.object_id = i.object_id and c.index_id = i.index_id
              and c.key_ordinal > 0) + ',' as Cles
    from sys.indexes i where i.index_id > 0)
select object_name(a.object_id) as [Table], a.name as EnTrop, b.name as RemplacePar
from k a join k b on b.object_id = a.object_id and b.index_id <> a.index_id
                 and b.Cles like a.Cles + '%' and len(b.Cles) > len(a.Cles)
join sys.tables t on t.object_id = a.object_id
order by 1, 2;
drop index IX_Commande_Double on dbo.Commande;
GO
