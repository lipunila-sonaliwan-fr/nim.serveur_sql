-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select count(*) as Lignes, count(ParrainId) as AvecParrain,
       avg(ParrainId * 1.0) as MoyenneDesConnus,
       (select sum(Port) from dbo.Commande where ClientId = -1)            as SommeVide,
       (select isnull(sum(Port), 0) from dbo.Commande where ClientId = -1) as SommeZero
from dbo.Client;
GO
