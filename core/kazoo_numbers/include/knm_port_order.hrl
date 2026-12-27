-ifndef(KNM_PORT_ORDER_HRL).

%% The states of an order for a port with a carrier, whichever carrier it is.
%% These are not the states of a port request, which can take several orders.
-define(ORDER_DRAFT, <<"draft">>).
-define(ORDER_SUBMITTED, <<"submitted">>).
-define(ORDER_EXCEPTION, <<"exception">>).
-define(ORDER_SCHEDULED, <<"scheduled">>).
-define(ORDER_ACTIVATING, <<"activating">>).
-define(ORDER_PORTED, <<"ported">>).
-define(ORDER_CANCELING, <<"canceling">>).
-define(ORDER_CANCELED, <<"canceled">>).

-define(KNM_PORT_ORDER_HRL, 'true').
-endif.
