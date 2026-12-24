-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop procedure if exists dbo.Commandes_de; drop type if exists dbo.ListeId;
create type dbo.ListeId as table(Id int not null primary key);
GO
create procedure dbo.Commandes_de @Clients dbo.ListeId readonly as
begin
    set nocount on;
    select o.ClientId, count(*) as Nb from dbo.Commande o
    join @Clients c on c.Id = o.ClientId group by o.ClientId order by o.ClientId;
end;
GO
declare @l dbo.ListeId;
insert @l values (101), (202), (303);
exec dbo.Commandes_de @l;
GO
