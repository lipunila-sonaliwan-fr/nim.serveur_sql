-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Avis;
create table dbo.Avis(AvisId int primary key, Note tinyint,
    ProduitId int constraint FK_Avis_Produit references dbo.Produit(ProduitId));
select object_name(f.parent_object_id) as [Table], c.name as Colonne, f.name as Contrainte
from sys.foreign_keys f
join sys.foreign_key_columns k on k.constraint_object_id = f.object_id
join sys.columns c on c.object_id = k.parent_object_id
                  and c.column_id = k.parent_column_id
where not exists (select 1 from sys.index_columns i
                  where i.object_id = k.parent_object_id
                    and i.column_id = k.parent_column_id and i.key_ordinal = 1);
GO
