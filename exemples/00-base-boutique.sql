-- SPDX-License-Identifier: AGPL-3.0-only ; © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
-- Base d'exemple du guide « Bien employer T-SQL ». Données fabriquées, toujours identiques.
-- Chargement : bin/serveur --mot_de_passe=... --script 00-base-boutique.sql
--         ou : bin/console -S 127.0.0.1,1433 -U sa -i 00-base-boutique.sql
use master;
drop database if exists Boutique;
create database Boutique;
GO
use Boutique;
set nocount on;
create table dbo.Client(
    ClientId  int          not null constraint PK_Client primary key,
    Code      varchar(10)  not null,
    Nom       nvarchar(60) not null,
    Ville     varchar(30)  not null,
    Courriel  varchar(80)  null,
    ParrainId int          null,
    Creation  datetime     not null);
create table dbo.Produit(
    ProduitId int           not null constraint PK_Produit primary key,
    Reference varchar(12)   not null,
    Libelle   nvarchar(60)  not null,
    Famille   varchar(20)   not null,
    Prix      decimal(10,2) not null);
create table dbo.Commande(
    CommandeId int          not null constraint PK_Commande primary key,
    ClientId   int          not null constraint FK_Commande_Client references dbo.Client(ClientId),
    Jour       datetime     not null,
    Statut     varchar(10)  not null,
    Port       decimal(8,2) not null);
create table dbo.Ligne(
    CommandeId int           not null constraint FK_Ligne_Commande references dbo.Commande(CommandeId),
    NumLigne   int           not null,
    ProduitId  int           not null constraint FK_Ligne_Produit references dbo.Produit(ProduitId),
    Quantite   int           not null,
    Prix       decimal(10,2) not null,
    constraint PK_Ligne primary key (CommandeId, NumLigne));
GO
-- une table de nombres de 1 à 100 000
create table dbo.Nombre(n int not null constraint PK_Nombre primary key);
with d as (select v from (values (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) x(v))
insert dbo.Nombre
select 1 + a.v + 10*b.v + 100*c.v + 1000*e.v + 10000*f.v
from d a cross join d b cross join d c cross join d e cross join d f;
GO
insert dbo.Client
select n, 'C' + right('00000' + cast(n as varchar(5)), 5),
       choose(1 + n % 8, N'Martin', N'Bernard', N'Le Goff', N'Durand', N'Morel', N'Petit', N'Roux', N'Kerann')
         + N' ' + cast(n as nvarchar(6)),
       choose(1 + n % 7, 'Paris', 'Brest', 'Lyon', 'Lille', 'Nantes', 'Dunkerque', 'Nice'),
       case when n % 9 = 0 then null else 'client' + cast(n as varchar(6)) + '@exemple.fr' end,
       case when n % 4 = 0 then n / 4 end,
       dateadd(minute, n * 97, '20220103 08:00')
from dbo.Nombre where n <= 5000;
insert dbo.Produit
select n, 'REF-' + right('0000' + cast(n as varchar(4)), 4), N'Article ' + cast(n as nvarchar(6)),
       choose(1 + n % 5, 'Papeterie', 'Bureau', 'Informatique', 'Jardin', 'Cuisine'),
       cast(1 + (n * 37) % 200 + 0.90 as decimal(10,2))
from dbo.Nombre where n <= 500;
insert dbo.Commande
select n, 1 + (n * 7919) % 4500, dateadd(minute, n * 10, '20250101 06:00'),
       case when n % 50 = 0 then 'ANNULEE' when n % 20 = 1 then 'NOUVELLE' else 'LIVREE' end,
       cast((n % 9) * 1.5 as decimal(8,2))
from dbo.Nombre;
insert dbo.Ligne
select x.CommandeId, x.n, x.ProduitId, 1 + (x.CommandeId + x.n) % 5, p.Prix
from (select c.n as CommandeId, l.n, 1 + (c.n * 31 + l.n * 17) % 480 as ProduitId
      from dbo.Nombre c cross join (values (1), (2), (3)) l(n)
      where l.n <= 1 + c.n % 3) x
join dbo.Produit p on p.ProduitId = x.ProduitId;
GO
create index IX_Commande_Client on dbo.Commande(ClientId, Jour) include (Statut, Port);
create index IX_Commande_Jour on dbo.Commande(Jour) include (ClientId, Statut, Port);
create unique index UX_Client_Code on dbo.Client(Code);
create index IX_Client_Nom on dbo.Client(Nom);
create index IX_Client_Ville on dbo.Client(Ville);
create index IX_Client_Creation on dbo.Client(Creation);
create index IX_Ligne_Produit on dbo.Ligne(ProduitId) include (Quantite, Prix);
GO
select 'Client' as [Table], count(*) as Lignes from dbo.Client
union all select 'Produit', count(*) from dbo.Produit
union all select 'Commande', count(*) from dbo.Commande
union all select 'Ligne', count(*) from dbo.Ligne;
