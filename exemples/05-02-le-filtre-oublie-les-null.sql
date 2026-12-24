-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select count(*) as Total,
       (select count(*) from dbo.Client
        where ParrainId <> 5)                       as Different,
       (select count(*) from dbo.Client
        where ParrainId <> 5 or ParrainId is null)  as AvecInconnus
from dbo.Client;
GO
