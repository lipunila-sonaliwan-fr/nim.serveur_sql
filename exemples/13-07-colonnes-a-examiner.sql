-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select object_name(c.object_id) as [Table], c.name as Colonne
from sys.columns c join sys.tables t on t.object_id = c.object_id
where t.name in ('Client', 'Produit', 'Commande')
  and (c.name like '%Nom%' or c.name like '%Courriel%' or c.name like '%Tel%'
       or c.name like '%Naissance%' or c.name like '%Adresse%')
order by 1, 2;
GO
